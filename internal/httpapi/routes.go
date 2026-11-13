package httpapi

import (
	"libseat/backend/internal/domain"
	"libseat/backend/internal/service"
)

type Parameter struct {
	Name, Type, Description string
	Required                bool
	Enum                    []string
}
type Route struct {
	Method, Path, ID, Summary, Auth, Response, Notes string
	Body                                             any
	Status                                           int
	Idempotency, Revision                            bool
	Query                                            []Parameter
}

func query(name, kind, description string) Parameter {
	return Parameter{Name: name, Type: kind, Description: description}
}
func requiredQuery(name, kind, description string) Parameter {
	p := query(name, kind, description)
	p.Required = true
	return p
}

var paging = []Parameter{query("limit", "integer", "默认 20，范围 1–100"), query("cursor", "string", "此用户和此查询的签名游标")}

func parameters(extra ...Parameter) []Parameter {
	return append(append([]Parameter(nil), paging...), extra...)
}
func get(path, id, summary, response string, q ...Parameter) Route {
	return Route{Method: "GET", Path: path, ID: id, Summary: summary, Response: response, Auth: "app", Status: 200, Query: q}
}
func command(method, path, id, summary string, body any, response string, status int, idem, revision bool, notes string) Route {
	return Route{Method: method, Path: path, ID: id, Summary: summary, Auth: "app", Body: body, Response: response, Status: status, Idempotency: idem, Revision: revision, Notes: notes}
}

// Routes is the executable contract catalogue used by chi registration,
// documentation generation and route coverage tests.
func Routes() []Route {
	empty := (*service.Empty)(nil)
	routes := []Route{
		get("/capabilities", "capabilities", "服务能力、验证模式及预算", "Capabilities"),
		get("/providers", "providers", "可用学校", "ProviderPage", paging...),
		get("/providers/{provider_id}", "provider", "学校能力与真实验证范围", "Provider"),
		command("POST", "/auth/challenges", "challenge_create", "创建账号绑定的登录验证码", (*service.ChallengeCreate)(nil), "Challenge", 201, false, false, "创建后仅返回一次 challenge_ticket；挑战 ID 不能替代证明。"),
		get("/auth/challenges/{challenge_id}", "challenge_get", "查询当前登录验证码", "Challenge"),
		command("POST", "/auth/challenges/{challenge_id}/refresh", "challenge_refresh", "更换登录验证码", empty, "Challenge", 200, false, false, "刷新互斥，递增 version 并轮换 challenge_ticket，旧证明和旧版本立即失效。"),
		command("POST", "/auth/login", "login", "学校认证并创建 App 会话", (*service.LoginInput)(nil), "AuthTokens", 200, false, false, "学校身份核验成功后才落库；token 仅在此响应返回，不进入通用幂等缓存。"),
		command("POST", "/auth/refresh", "refresh", "原子轮换 App 刷新凭证", (*service.RefreshInput)(nil), "AuthTokens", 200, false, false, "refresh 一次性消费；重用撤销整个设备 family 及当前 access token。响应 no-store。"),
		command("POST", "/auth/logout", "logout", "撤销当前 App 设备会话", empty, "Acknowledgement", 200, false, false, "退出立即影响该设备 access token；已经撤销的 token 再请求返回 401。"),
		get("/auth/sessions", "sessions", "当前用户的设备会话", "SessionPage", paging...),
		command("DELETE", "/auth/sessions/{session_id}", "session_delete", "撤销指定设备会话", nil, "Acknowledgement", 200, false, false, "用户归属校验；已撤销记录可重复操作，使用另一有效会话认证。"),
		command("POST", "/auth/logout-all", "logout_all", "撤销全部 App 会话", empty, "Acknowledgement", 200, false, false, "撤销全部 access/refresh family；不会假装调用未知学校注销接口。"),
		get("/me", "me", "当前 App 用户", "User"),
		command("PATCH", "/me", "me_patch", "修改用户信息", (*service.MePatch)(nil), "User", 200, false, true, "至少提供一个字段；修改 timezone 不改变既有任务日期。"),
		get("/me/preferences", "preferences", "默认预约偏好", "Preferences"),
		command("PUT", "/me/preferences", "preferences_put", "完整替换默认偏好", (*service.PreferencesInput)(nil), "Preferences", 200, false, true, "既有 Task 与 BookingAttempt 快照不变。"),
		get("/provider-accounts", "accounts", "当前用户绑定的学校账号", "AccountPage", paging...),
		command("POST", "/provider-accounts", "account_create", "验证并绑定学校账号", (*service.BindInput)(nil), "ProviderAccount", 201, true, false, "学校身份唯一约束；并发同键只有一个账号命令，处理中返回 COMMAND_IN_PROGRESS。"),
		get("/provider-accounts/{account_id}", "account", "绑定账号详情", "ProviderAccount"),
		command("PATCH", "/provider-accounts/{account_id}/credentials", "credentials", "更新或删除保存凭证授权", (*service.CredentialsInput)(nil), "ProviderAccount", 200, true, true, "传密码时先真实验证；仅 remember_credential=false 可删除保存密码并取消未执行任务，禁止丢弃未知操作。"),
		command("POST", "/provider-accounts/{account_id}/session/check", "session_check", "只读核查学校会话", empty, "ProviderAccount", 200, false, false, "学校确认失效时更新 session_status=expired；网络错误保留旧会话并返回依赖错误。"),
		command("POST", "/provider-accounts/{account_id}/session/refresh", "session_refresh", "恢复学校登录", (*service.SessionRefreshInput)(nil), "ProviderAccount", 200, true, false, "与该账号操作互斥；新 generation 使旧计划失效，不重发预约。"),
		command("DELETE", "/provider-accounts/{account_id}", "account_delete", "移除绑定与加密凭证", nil, "ProviderAccount", 200, false, false, "删除墓碑可重复；取消本地未执行任务，已有学校预约仍保留；未知学校结果返回 RESULT_UNCERTAIN。"),
		get("/provider-accounts/{account_id}/library/settings", "library_settings", "学校时长、开闭馆及验证码规则", "LibrarySettings", query("refresh", "boolean", "只读刷新仍遵循全局节流")),
		get("/provider-accounts/{account_id}/library/filters", "library_filters", "日期、楼馆与房间元数据", "LibraryFilters", query("refresh", "boolean", "不绕过节流")),
		get("/provider-accounts/{account_id}/library/buildings", "library_buildings", "学校楼馆", "BuildingPage", paging...),
		get("/provider-accounts/{account_id}/library/buildings/{building_id}/floors", "library_floors", "指定楼馆的楼层", "FloorPage", paging...),
		get("/provider-accounts/{account_id}/library/rooms", "library_rooms", "学校房间及原统计含义", "RoomPage", parameters(query("building_id", "string", "可选楼馆"), query("floor", "integer", "可选楼层"), query("date", "string", "YYYY-MM-DD，默认用户时区当天"))...),
		get("/provider-accounts/{account_id}/library/rooms/{room_id}", "library_room", "已知房间详情", "RoomResult", query("date", "string", "YYYY-MM-DD，默认当天")),
		get("/provider-accounts/{account_id}/library/rooms/{room_id}/layout", "library_layout", "座位图与设施状态", "LayoutResult", query("date", "string", "YYYY-MM-DD，默认当天"), query("refresh", "boolean", "不绕过节流")),
		get("/provider-accounts/{account_id}/library/seats", "library_seats", "指定时段的实际可用座位", "SeatPage", parameters(requiredQuery("date", "string", "YYYY-MM-DD"), requiredQuery("start_time", "string", "HH:MM"), requiredQuery("end_time", "string", "HH:MM，结束可 24:00"), query("building_id", "string", "可选楼馆"), query("room_id", "string", "可选房间"))...),
		get("/provider-accounts/{account_id}/library/seats/{seat_id}/time-slots", "library_slots", "座位合法起止项", "TimeSlots", requiredQuery("date", "string", "YYYY-MM-DD"), query("start_time", "string", "选定的 HH:MM 或当天 now")),
		get("/provider-accounts/{account_id}/library/availability", "library_availability", "实际检索窗口按房间汇总", "AvailabilityPage", parameters(requiredQuery("date", "string", "YYYY-MM-DD"), requiredQuery("start_time", "string", "HH:MM"), requiredQuery("duration_minutes", "integer", "60–360"), query("building_id", "string", "可选楼馆"), query("room_id", "string", "可选房间"))...),
		get("/provider-accounts/{account_id}/overview", "overview", "当前预约、默认偏好、日期及任务聚合", "Overview", query("date", "string", "YYYY-MM-DD，默认当天")),
		command("POST", "/booking-plans", "plan_create", "只读检索预约方案", (*domain.Arrangement)(nil), "Plan", 201, false, false, "计划有效期为本地两分钟预算，不代表锁座；日期与 fallback 严格校验。"),
		get("/booking-plans/{plan_id}", "plan", "查询计划与过期标志", "Plan"),
		command("POST", "/booking-plans/{plan_id}/refresh", "plan_refresh", "重新检索并更新计划版本", empty, "Plan", 200, false, true, "非终态尝试存在时禁止刷新；明确刷新可更新过期计划，不改变原安排。"),
		command("DELETE", "/booking-plans/{plan_id}", "plan_delete", "删除本地计划", nil, "Plan", 200, false, false, "墓碑可重放；有非终态尝试时返回状态冲突。"),
		command("POST", "/booking-attempts", "attempt_create", "持久化并开始即时预约", (*service.AttemptCreate)(nil), "BookingAttempt", 202, true, false, "冻结计划快照，在后台执行；同计划最多一个非终态尝试；HTTP 断开不取消。"),
		get("/booking-attempts", "attempts", "预约尝试列表", "AttemptPage", parameters(query("account_id", "string", "绑定账号"), query("status", "string", "尝试状态"))...),
		get("/booking-attempts/{attempt_id}", "attempt", "预约尝试状态与结果", "BookingAttempt"),
		get("/booking-attempts/{attempt_id}/challenge", "attempt_challenge", "人工预约当前验证码", "Challenge"),
		command("POST", "/booking-attempts/{attempt_id}/challenge/refresh", "attempt_challenge_refresh", "互斥更换人工验证码", (*service.ChallengeRefreshInput)(nil), "Challenge", 200, false, false, "仅 awaiting_challenge；version 必须匹配；旧挑战立即不可消费。人工图片总预算 5 张。"),
		command("POST", "/booking-attempts/{attempt_id}/challenge/answer", "attempt_answer", "保存点选并由后台验证提交", (*service.ChallengeAnswerInput)(nil), "BookingAttempt", 202, true, false, "原图整数坐标，按顺序，单次消费；同键重放不再次校验或预约。"),
		command("POST", "/booking-attempts/{attempt_id}/cancel", "attempt_cancel", "取消尚未提交的即时尝试", empty, "BookingAttempt", 200, true, false, "submitting/reconciling 返回 RESULT_UNCERTAIN；不会自动取消学校预约；任务生成的尝试通过 Task 控制。"),
		get("/reservations", "reservations", "同步后的学校当前与未来预约", "ReservationPage", parameters(query("account_id", "string", "绑定账号，可省略查询当前用户所有绑定"), query("date", "string", "YYYY-MM-DD"), query("status", "string", "规范化状态"))...),
		get("/reservations/history", "reservation_history", "学校历史规范化分页", "ReservationPage", parameters(query("account_id", "string", "绑定账号"))...),
		get("/reservations/{reservation_id}", "reservation", "归属已确认的预约快照", "Reservation"),
		command("POST", "/reservations/{reservation_id}/sync", "reservation_sync", "核查此预约的学校状态", empty, "Reservation", 200, false, false, "学校暂时查不到时 sync_state=not_found，allowed_actions=[]；不推断已取消。"),
		get("/reservation-operations", "operations", "预约动作 ledger 状态", "OperationPage", parameters(query("reservation_id", "string", "预约 ID"), query("status", "string", "queued/running/reconciling/succeeded/failed"))...),
		get("/reservation-operations/{operation_id}", "operation", "预约动作及核验结果", "ReservationOperation"),
		command("POST", "/tasks", "task_create", "创建持久化一次性自动任务", (*service.TaskCreate)(nil), "Task", 201, true, false, "返回前 Task 已入库；手机离线及服务重启不丢任务；必须有存储凭证授权及 OCR 配置。"),
		get("/tasks", "tasks", "一次性任务列表", "TaskPage", parameters(query("account_id", "string", "绑定账号"), query("status", "string", "任务状态"), query("run_from", "string", "RFC3339，含边界"), query("run_until", "string", "RFC3339，含边界"))...),
		get("/tasks/{task_id}", "task", "任务阶段、预算与预约结果", "Task"),
		command("PATCH", "/tasks/{task_id}", "task_patch", "修改未执行任务", (*service.TaskPatch)(nil), "Task", 200, false, true, "仅 scheduled/paused 且无活动执行租约；原偏好不会隐式改变任务。"),
		command("POST", "/tasks/{task_id}/pause", "task_pause", "请求安全检查点暂停", empty, "Task", 200, false, true, "提交前生效；submitting/reconciling 禁止暂停核验；运行阶段可返回 pause_requested=true。"),
		command("POST", "/tasks/{task_id}/resume", "task_resume", "恢复暂停任务", empty, "Task", 200, false, true, "仅 paused 且 deadline 未过；不会重新解释预约日期。"),
		command("POST", "/tasks/{task_id}/cancel", "task_cancel", "取消或请求提交后核验", empty, "Task", 200, true, false, "提交前取消；提交后 cancel_requested=true 并继续核验，可能 succeeded，绝不自动退座。"),
		command("POST", "/tasks/{task_id}/retry", "task_retry", "创建新 ID 的重试任务", (*service.TaskRetryInput)(nil), "Task", 201, true, false, "仅已确认 failed/expired 且没有未知 ledger；复制原精确日期，需新运行窗口。"),
		get("/tasks/{task_id}/events", "task_events", "任务的持久化事件", "EventPage", paging...),
		command("POST", "/schedules", "schedule_create", "创建周周期规则", (*service.ScheduleCreate)(nil), "Schedule", 201, true, false, "school_opening 在所选星期的上海时间 06:30–07:00 分散执行并预约当日座位，早于 07:00 的自习缩小执行窗口；执行点持久化，重启不重新抽取。clock 保留指定时间模式与 DST 处理。每次 occurrence 持久化独立 Task。"),
		get("/schedules", "schedules", "周期规则列表", "SchedulePage", parameters(query("account_id", "string", "绑定账号"), query("enabled", "boolean", "启用状态"))...),
		get("/schedules/{schedule_id}", "schedule", "周期规则与下一执行点", "Schedule"),
		command("PATCH", "/schedules/{schedule_id}", "schedule_patch", "修改周期规则", (*service.SchedulePatch)(nil), "Schedule", 200, false, true, "只影响尚未生成的 occurrence；已生成任务快照保持不变。"),
		command("DELETE", "/schedules/{schedule_id}", "schedule_delete", "停止生成未来任务", nil, "Schedule", 200, false, false, "墓碑可重复删除；existing_task_count 返回已生成数量，不暗中取消这些任务。"),
		get("/schedules/{schedule_id}/tasks", "schedule_tasks", "此规则已生成的独立任务", "TaskPage", paging...),
		get("/event-log", "event_log", "持久化事件补偿", "EventPage", parameters(query("account_id", "string", "绑定账号"), query("task_id", "string", "任务 ID"), query("type", "string", "事件类型"))...),
		get("/events", "events", "SSE 用户事件流", "EventStream", query("ticket", "string", "一次性短期票据，与 Bearer 二选一")),
		command("POST", "/events/tickets", "event_ticket", "创建一次性 SSE 票据", empty, "EventTicket", 201, false, false, "60 秒本地预算、仅使用一次；绑定当前 App 会话，响应 no-store。"),
		get("/devices", "devices", "通知设备列表", "DevicePage", paging...),
		command("POST", "/devices", "device_create", "注册通知设备", (*service.DeviceCreate)(nil), "Device", 201, true, false, "installation_id 对每用户唯一，凭证 AEAD 加密；未配置原生推送时不会声称已推送。"),
		command("PATCH", "/devices/{device_id}", "device_patch", "修改通知设备", (*service.DevicePatch)(nil), "Device", 200, false, false, "只更新本用户设备；空推送凭证显式清除。"),
		command("DELETE", "/devices/{device_id}", "device_delete", "移除通知设备凭证", nil, "Device", 200, false, false, "墓碑可重复删除，删除不撤销独立 App session。"),
		get("/me/notification-preferences", "notification_preferences", "通知订阅与安静时间", "NotificationPreferences"),
		command("PUT", "/me/notification-preferences", "notification_preferences_put", "完整替换通知偏好", (*service.NotificationPreferencesInput)(nil), "NotificationPreferences", 200, false, true, "空 event_types 表示全部；安静时间用于未来原生推送，站内通知与任务不暂停。"),
		get("/notifications", "notifications", "站内通知列表", "NotificationPage", parameters(query("read", "boolean", "已读状态"))...),
		get("/notifications/{notification_id}", "notification", "站内通知详情", "Notification"),
		command("POST", "/notifications/{notification_id}/read", "notification_read", "标记一条通知已读", empty, "Notification", 200, false, false, "重复成功，只改变本地状态。"),
		command("POST", "/notifications/read-all", "notifications_read_all", "按事件边界标记已读", (*service.ReadAllInput)(nil), "ReadAllResult", 200, false, false, "仅标记当前用户 through_event_id 及之前的通知，不影响随后到达的消息。"),
		get("/health/live", "live", "进程存活", "Liveness"),
		get("/health/ready", "ready", "数据库、执行器与 OCR 就绪", "Readiness"),
		get("/metrics", "metrics", "低基数 Prometheus 文本指标", "Metrics"),
	}
	for _, action := range []string{"check-in", "leave", "return", "stop", "cancel"} {
		routes = append(routes, command("POST", "/reservations/{reservation_id}/actions/"+action, "reservation_action_"+action, "执行预约动作 "+action, empty, "ReservationOperation", 202, true, false, "与所有账号写操作共享持久化锁；发送前写 ledger，GET 学校动作也绝不自动重试；返回成功仅在学校状态核验后产生。"))
	}
	for i := range routes {
		for j := range routes[i].Query {
			if routes[i].Query[j].Name == "status" {
				switch routes[i].ID {
				case "tasks":
					routes[i].Query[j].Enum = []string{"scheduled", "paused", "waiting_open", "authenticating", "planning", "verifying", "submitting", "reconciling", "retry_wait", "succeeded", "failed", "cancelled", "expired"}
				case "attempts":
					routes[i].Query[j].Enum = []string{"queued", "planning", "awaiting_challenge", "verifying", "submitting", "reconciling", "succeeded", "failed", "cancelled", "expired"}
				case "operations":
					routes[i].Query[j].Enum = []string{"queued", "running", "reconciling", "succeeded", "failed"}
				case "reservations":
					routes[i].Query[j].Enum = []string{"reserved", "in_use", "away", "completed", "cancelled", "missed", "unknown"}
				}
			}
		}
		switch routes[i].ID {
		case "capabilities", "providers", "provider", "challenge_create", "login", "refresh", "live":
			routes[i].Auth = "public"
		case "challenge_get", "challenge_refresh":
			routes[i].Auth = "challenge"
		case "ready", "metrics":
			routes[i].Auth = "ops"
		case "events":
			routes[i].Auth = "event"
		}
	}
	return routes
}
