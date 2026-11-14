package domain

import "time"

// LNU upstream date and discrete minute values always use school local time.
const SchoolTimezone = "Asia/Shanghai"

type User struct {
	ID          string    `json:"id"`
	DisplayName string    `json:"display_name"`
	Timezone    string    `json:"timezone"`
	CreatedAt   time.Time `json:"created_at"`
	Revision    int64     `json:"revision"`
}

type ProviderAccount struct {
	ID                 string     `json:"id"`
	ProviderID         string     `json:"provider_id"`
	MaskedUsername     string     `json:"school_username_masked"`
	SessionStatus      string     `json:"session_status"`
	CredentialsStored  bool       `json:"credentials_stored"`
	AutoLoginAvailable bool       `json:"auto_login_available"`
	SessionCheckedAt   *time.Time `json:"session_checked_at"`
	Revision           int64      `json:"revision"`
	CreatedAt          time.Time  `json:"created_at"`
	Deleted            bool       `json:"deleted"`
	UserID             string     `json:"-"`
	Username           string     `json:"-"`
	SchoolUserID       string     `json:"-"`
	Generation         int64      `json:"-"`
}

type Session struct {
	ID         string    `json:"id"`
	DeviceID   string    `json:"device_id"`
	CreatedAt  time.Time `json:"created_at"`
	LastSeenAt time.Time `json:"last_seen_at"`
	ExpiresAt  time.Time `json:"expires_at"`
	IsCurrent  bool      `json:"is_current"`
	Revoked    bool      `json:"revoked"`
}

type Principal struct{ UserID, SessionID string }

// SchoolSession is internal and cannot be serialized into an App response.
type SchoolSession struct {
	Token, Username, UserID, AccountID string `json:"-"`
	Generation                         int64  `json:"-"`
}

type DeviceInfo struct {
	InstallationID string `json:"installation_id" doc:"设备安装标识，1–128 字符"`
	Platform       string `json:"platform" doc:"ios / android / web / other"`
	Name           string `json:"name,omitempty" doc:"设备名称，最多 80 字符"`
}

type AuthTokens struct {
	AccessToken      string          `json:"access_token"`
	TokenType        string          `json:"token_type"`
	ExpiresIn        int64           `json:"expires_in"`
	RefreshToken     string          `json:"refresh_token"`
	RefreshExpiresIn int64           `json:"refresh_expires_in"`
	User             User            `json:"user"`
	ProviderAccount  ProviderAccount `json:"provider_account"`
}

type Verification struct {
	Mode             string `json:"mode" doc:"auto / manual / none；none 仅在学校明确关闭验证码时可用"`
	ChallengeID      string `json:"challenge_id,omitempty" doc:"manual 时必填，本地挑战 ID"`
	ChallengeVersion int64  `json:"challenge_version,omitempty" doc:"manual 时必填，当前挑战版本"`
	ChallengeTicket  string `json:"challenge_ticket,omitempty" doc:"manual 时必填，创建挑战时的一次性证明"`
	Answer           string `json:"answer,omitempty" doc:"manual 登录验证码，4 位字母数字"`
}

type Target struct {
	BuildingID string   `json:"building_id" doc:"学校楼馆 ID，字符串"`
	RoomID     string   `json:"room_id" doc:"学校房间 ID，必须属于该楼馆"`
	SeatNames  []string `json:"seat_names" doc:"有序座位号；空数组表示该房间任意座位"`
}

type Fallback struct {
	AllowShorter       bool `json:"allow_shorter" doc:"允许缩短，默认 false"`
	MinDurationMinutes int  `json:"min_duration_minutes" doc:"缩短下限，60–360；未填时 60"`
	AllowLaterStart    bool `json:"allow_later_start" doc:"允许顺延，默认 false；日期不变"`
}

type ArrangementTemplate struct {
	StartMode       string   `json:"start_mode" doc:"fixed / now；任务模板必须 fixed"`
	StartTime       string   `json:"start_time,omitempty" doc:"fixed 时必填，HH:MM，不允许 24:00"`
	DurationMinutes int      `json:"duration_minutes" doc:"60–360 分钟，并遵循更严格的学校规则"`
	Targets         []Target `json:"targets" doc:"有序房间列表，1–20 项"`
	Fallback        Fallback `json:"fallback" doc:"明确授权的缩短和顺延范围"`
}

type Arrangement struct {
	ProviderAccountID string   `json:"provider_account_id" doc:"当前用户的学校账号 ID"`
	BookingDate       string   `json:"booking_date" doc:"具体日期 YYYY-MM-DD，不接受 tomorrow"`
	Timezone          string   `json:"timezone" doc:"IANA 时区，默认 Asia/Shanghai"`
	StartMode         string   `json:"start_mode" doc:"fixed / now；未来日期必须 fixed"`
	StartTime         string   `json:"start_time,omitempty" doc:"fixed 时必填 HH:MM"`
	DurationMinutes   int      `json:"duration_minutes" doc:"60–360 分钟"`
	Targets           []Target `json:"targets" doc:"按顺序尝试的房间及座位清单"`
	Fallback          Fallback `json:"fallback" doc:"允许调整的范围"`
}

func (t ArrangementTemplate) For(account, date, timezone string) Arrangement {
	return Arrangement{account, date, timezone, t.StartMode, t.StartTime, t.DurationMinutes, t.Targets, t.Fallback}
}

type Actual struct {
	Timezone     string `json:"timezone"`
	BookingDate  string `json:"booking_date"`
	BuildingID   string `json:"building_id"`
	BuildingName string `json:"building_name"`
	RoomID       string `json:"room_id"`
	RoomName     string `json:"room_name"`
	Floor        int    `json:"floor"`
	SeatID       string `json:"seat_id"`
	SeatName     string `json:"seat_name"`
	StartTime    string `json:"start_time"`
	EndTime      string `json:"end_time"`
	StartMinutes int    `json:"start_minutes"`
	EndMinutes   int    `json:"end_minutes"`
	StartValue   string `json:"-"`
	EndValue     string `json:"-"`
}

type Adjustment struct {
	Reason string `json:"reason"`
	From   string `json:"from"`
	To     string `json:"to"`
}

type Plan struct {
	ID                    string       `json:"id"`
	Revision              int64        `json:"revision"`
	ExpiresAt             time.Time    `json:"expires_at"`
	ArrangementSnapshot   Arrangement  `json:"arrangement_snapshot"`
	Actual                Actual       `json:"actual"`
	Adjustments           []Adjustment `json:"adjustments"`
	AvailabilityCheckedAt time.Time    `json:"availability_checked_at"`
	Expired               bool         `json:"expired"`
	Deleted               bool         `json:"deleted"`
}

type Click struct {
	X int `json:"x" doc:"原图整数 x 坐标，0 <= x < image_width"`
	Y int `json:"y" doc:"原图整数 y 坐标，0 <= y < image_height"`
}

type Challenge struct {
	ID              string    `json:"id"`
	Version         int64     `json:"version"`
	Type            string    `json:"type"`
	Image           string    `json:"image"`
	HintImage       string    `json:"hint_image"`
	ImageWidth      int       `json:"image_width"`
	ImageHeight     int       `json:"image_height"`
	RequiredCount   int       `json:"required_count"`
	ExpiresAt       time.Time `json:"expires_at"`
	ServerTime      time.Time `json:"server_time"`
	ChallengeTicket string    `json:"challenge_ticket,omitempty"`
}

type BookingAttempt struct {
	ID               string     `json:"id"`
	PlanID           string     `json:"plan_id"`
	PlanRevision     int64      `json:"plan_revision"`
	PlanSnapshot     Plan       `json:"plan_snapshot"`
	VerificationMode string     `json:"verification_mode"`
	Status           string     `json:"status"`
	ReservationID    *string    `json:"reservation_id"`
	LastError        *Error     `json:"last_error"`
	ChallengeID      *string    `json:"challenge_id"`
	CaptchaRefreshes int        `json:"captcha_refreshes"`
	TaskID           *string    `json:"task_id"`
	ClientReference  string     `json:"client_reference"`
	CreatedAt        time.Time  `json:"created_at"`
	UpdatedAt        time.Time  `json:"updated_at"`
	NextAttemptAt    *time.Time `json:"next_attempt_at"`
}

type RetryPolicy struct {
	MaxBookingAttempts            int `json:"max_booking_attempts" doc:"1–5，默认 3；只有明确失败才重试学校预约"`
	MaxCaptchaRefreshesPerAttempt int `json:"max_captcha_refreshes_per_attempt" doc:"1–5，默认 3"`
	MaxLoginAttempts              int `json:"max_login_attempts" doc:"0–2，默认 1"`
	MinIntervalMS                 int `json:"min_interval_ms" doc:"1000–60000，默认 1000"`
}

type Task struct {
	ID                  string      `json:"id"`
	Revision            int64       `json:"revision"`
	Kind                string      `json:"kind"`
	ProviderAccountID   string      `json:"provider_account_id"`
	RunAt               time.Time   `json:"run_at"`
	DeadlineAt          time.Time   `json:"deadline_at"`
	Timezone            string      `json:"timezone"`
	ArrangementSnapshot Arrangement `json:"arrangement_snapshot"`
	RetryPolicy         RetryPolicy `json:"retry_policy"`
	Status              string      `json:"status"`
	CancelRequested     bool        `json:"cancel_requested"`
	PauseRequested      bool        `json:"pause_requested"`
	AttemptCount        int         `json:"attempt_count"`
	LoginAttempts       int         `json:"login_attempts"`
	LastError           *Error      `json:"last_error"`
	NextAttemptAt       *time.Time  `json:"next_attempt_at"`
	BookingAttemptID    *string     `json:"booking_attempt_id"`
	ReservationID       *string     `json:"reservation_id"`
	ScheduleID          *string     `json:"schedule_id"`
	ClientReference     string      `json:"client_reference"`
	CreatedAt           time.Time   `json:"created_at"`
	UpdatedAt           time.Time   `json:"updated_at"`
	ResultMessage       string      `json:"result_message"`
}

type Schedule struct {
	ID                    string              `json:"id"`
	Revision              int64               `json:"revision"`
	ProviderAccountID     string              `json:"provider_account_id"`
	Timezone              string              `json:"timezone"`
	Weekdays              []int               `json:"weekdays"`
	TimingMode            string              `json:"timing_mode,omitempty"`
	Times                 []string            `json:"times"`
	BookingDateOffsetDays int                 `json:"booking_date_offset_days"`
	Arrangement           ArrangementTemplate `json:"arrangement"`
	WindowSeconds         int                 `json:"window_seconds"`
	RetryPolicy           RetryPolicy         `json:"retry_policy"`
	Enabled               bool                `json:"enabled"`
	NextRunAt             *time.Time          `json:"next_run_at"`
	CreatedAt             time.Time           `json:"created_at"`
	Deleted               bool                `json:"deleted"`
	ExistingTaskCount     int                 `json:"existing_task_count"`
}

type Reservation struct {
	Timezone              string     `json:"timezone"`
	ID                    string     `json:"id"`
	ProviderAccountID     string     `json:"provider_account_id"`
	UpstreamReservationID string     `json:"upstream_reservation_id"`
	BookingDate           string     `json:"booking_date"`
	BuildingID            string     `json:"building_id"`
	BuildingName          string     `json:"building_name"`
	RoomID                string     `json:"room_id"`
	RoomName              string     `json:"room_name"`
	SeatID                string     `json:"seat_id"`
	SeatName              string     `json:"seat_name"`
	Location              string     `json:"location"`
	StartTime             string     `json:"start_time"`
	EndTime               string     `json:"end_time"`
	Status                string     `json:"status"`
	UpstreamStatus        string     `json:"upstream_status"`
	AllowedActions        []string   `json:"allowed_actions"`
	SyncedAt              time.Time  `json:"synced_at"`
	SyncState             string     `json:"sync_state"`
	CheckInDeadline       *time.Time `json:"check_in_deadline"`
	ReturnDeadline        *time.Time `json:"return_deadline"`
	CreatedAt             time.Time  `json:"created_at"`
}

type ReservationOperation struct {
	ID            string     `json:"id"`
	ReservationID string     `json:"reservation_id"`
	Action        string     `json:"action"`
	Status        string     `json:"status"`
	Result        string     `json:"result"`
	LastError     *Error     `json:"last_error"`
	CreatedAt     time.Time  `json:"created_at"`
	UpdatedAt     time.Time  `json:"updated_at"`
	NextAttemptAt *time.Time `json:"next_attempt_at"`
}

type Event struct {
	EventID    string         `json:"event_id"`
	Type       string         `json:"type"`
	OccurredAt time.Time      `json:"occurred_at"`
	AccountID  *string        `json:"provider_account_id"`
	TaskID     *string        `json:"task_id"`
	ResourceID string         `json:"resource_id"`
	Data       map[string]any `json:"data"`
	Sequence   int64          `json:"-"`
}

type Preferences struct {
	Revision  int64                          `json:"revision"`
	Providers map[string]ArrangementTemplate `json:"providers"`
}

type NotificationPreferences struct {
	Revision   int64    `json:"revision"`
	EventTypes []string `json:"event_types"`
	QuietStart *string  `json:"quiet_start"`
	QuietEnd   *string  `json:"quiet_end"`
	Timezone   string   `json:"timezone"`
}

type Device struct {
	ID             string    `json:"id"`
	InstallationID string    `json:"installation_id"`
	Platform       string    `json:"platform"`
	PushProvider   string    `json:"push_provider"`
	PushConfigured bool      `json:"push_configured"`
	Enabled        bool      `json:"enabled"`
	CreatedAt      time.Time `json:"created_at"`
	Deleted        bool      `json:"deleted"`
}

type Notification struct {
	ID        string         `json:"id"`
	EventID   string         `json:"event_id"`
	Type      string         `json:"type"`
	Title     string         `json:"title"`
	Data      map[string]any `json:"data"`
	Read      bool           `json:"read"`
	CreatedAt time.Time      `json:"created_at"`
}

type Page struct {
	Items      []any   `json:"items"`
	NextCursor *string `json:"next_cursor"`
}

type Building struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}
type Room struct {
	ID                 string         `json:"id"`
	Name               string         `json:"name"`
	BuildingID         string         `json:"building_id"`
	Floor              int            `json:"floor"`
	MaxDurationMinutes int            `json:"max_duration_minutes"`
	Statistics         map[string]int `json:"statistics"`
}
type Filters struct {
	Dates     []string   `json:"dates"`
	Buildings []Building `json:"buildings"`
	Rooms     []Room     `json:"rooms"`
}
type OpenClose struct {
	BuildingID string `json:"building_id"`
	Open       string `json:"open"`
	Close      string `json:"close"`
}
type LibrarySettings struct {
	MinDurationMinutes     int         `json:"min_duration_minutes"`
	MaxDurationMinutes     int         `json:"max_duration_minutes"`
	BookingCaptchaRequired bool        `json:"booking_captcha_required"`
	LoginCaptchaRequired   bool        `json:"login_captcha_required"`
	BuildingOpenClose      []OpenClose `json:"building_open_close"`
	BookingReleaseTime     *string     `json:"booking_release_time"`
	CheckedAt              time.Time   `json:"checked_at"`
}
type Seat struct {
	ID         string `json:"id"`
	Name       string `json:"name"`
	RoomID     string `json:"room_id"`
	RoomName   string `json:"room_name"`
	BuildingID string `json:"building_id"`
	Enabled    bool   `json:"enabled"`
	Status     string `json:"status"`
	Window     bool   `json:"window"`
	Power      bool   `json:"power"`
	Computer   bool   `json:"computer"`
	X          *int   `json:"x"`
	Y          *int   `json:"y"`
}
type TimeOption struct {
	ID    string `json:"id"`
	Value string `json:"value"`
}
type SchoolCaptcha struct {
	Token, Image, HintImage string `json:"-"`
	RequiredCount           int    `json:"-"`
}
type SchoolUser struct{ ID, Username, Name string }
