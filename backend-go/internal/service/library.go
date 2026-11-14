package service

import (
	"context"
	"sort"
	"strconv"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

type LibraryQuery struct {
	Date, Building, Floor, Room, Seat, Start, End, Cursor string
	Duration, Limit                                       int
	Refresh                                               bool
}

func (s *Service) libraryDate(ctx context.Context, user, date string) (string, error) {
	_, e := s.DB.User(ctx, user)
	if e != nil {
		return "", e
	}
	loc, e := time.LoadLocation(domain.SchoolTimezone)
	if e != nil {
		return "", e
	}
	if date == "" {
		date = s.clock().In(loc).Format("2006-01-02")
	}
	d, e := time.ParseInLocation("2006-01-02", date, loc)
	if e != nil || d.Format("2006-01-02") != date {
		return "", domain.Invalid("date 须为 YYYY-MM-DD")
	}
	return date, nil
}
func roomIn(f domain.Filters, id string) (domain.Room, error) {
	for _, r := range f.Rooms {
		if r.ID == id {
			return r, nil
		}
	}
	return domain.Room{}, domain.NotFound()
}
func (s *Service) Library(ctx context.Context, user, accountID, operation string, q LibraryQuery) (any, error) {
	account, e := s.account(ctx, user, accountID, false)
	if e != nil {
		return nil, e
	}
	if operation == "settings" {
		return s.Provider.Settings(ctx)
	}
	date, e := s.libraryDate(ctx, user, q.Date)
	if e != nil {
		return nil, e
	}
	for _, id := range []string{q.Building, q.Room, q.Seat} {
		if id != "" && !domain.ValidID(id) {
			return nil, domain.Invalid("楼馆、房间或座位 ID 无效")
		}
	}
	session, e := s.schoolSession(ctx, account)
	if e != nil {
		return nil, e
	}
	filters, e := s.Provider.Filters(ctx, session)
	if e != nil {
		return nil, e
	}
	checked := s.clock()
	if q.Building != "" {
		known := false
		for _, b := range filters.Buildings {
			if b.ID == q.Building {
				known = true
			}
		}
		if !known {
			return nil, domain.NotFound()
		}
	}
	if q.Room != "" {
		room, e := roomIn(filters, q.Room)
		if e != nil {
			return nil, e
		}
		if q.Building != "" && q.Building != room.BuildingID {
			return nil, domain.Invalid("房间不属于指定楼馆")
		}
		q.Building = room.BuildingID
	}
	if operation == "filters" {
		return map[string]any{"dates": filters.Dates, "buildings": filters.Buildings, "rooms": filters.Rooms, "checked_at": checked, "stale": false}, nil
	}
	if operation == "buildings" {
		items := []libraryItem{}
		for _, b := range filters.Buildings {
			items = append(items, libraryItem{b.ID, b})
		}
		return s.libraryPage(user, accountID, operation, q, items, checked)
	}
	if operation == "floors" {
		values, e := s.Provider.Floors(ctx, session, q.Building)
		if e != nil {
			return nil, e
		}
		items := []libraryItem{}
		for _, v := range values {
			id, _ := v["id"].(string)
			if !domain.ValidID(id) {
				return nil, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校楼层缺少有效 ID")
			}
			items = append(items, libraryItem{id, v})
		}
		return s.libraryPage(user, accountID, operation, q, items, s.clock())
	}
	if !contains(filters.Dates, date) {
		return nil, domain.Err(422, "BOOKING_NOT_OPEN", "此日期尚未开放预约")
	}
	switch operation {
	case "rooms", "room":
		rooms := []domain.Room{}
		buildings := filters.Buildings
		if q.Building != "" {
			buildings = []domain.Building{{ID: q.Building}}
		}
		for _, b := range buildings {
			values, e := s.Provider.Rooms(ctx, session, b.ID, date)
			if e != nil {
				return nil, e
			}
			for _, r := range values {
				if q.Room != "" && r.ID != q.Room {
					continue
				}
				if q.Floor != "" && strconv.Itoa(r.Floor) != q.Floor {
					continue
				}
				rooms = append(rooms, r)
			}
		}
		if operation == "room" {
			if len(rooms) == 0 {
				return nil, domain.NotFound()
			}
			return map[string]any{"room": rooms[0], "checked_at": s.clock(), "stale": false}, nil
		}
		items := []libraryItem{}
		for _, r := range rooms {
			items = append(items, libraryItem{r.ID, r})
		}
		q.Date = date
		page, e := s.libraryPage(user, accountID, operation, q, items, s.clock())
		page["date"], page["statistics_scope"] = date, "current_school_room_statistics"
		return page, e
	case "layout":
		layout, e := s.Provider.Layout(ctx, session, q.Room, date)
		if e != nil {
			return nil, e
		}
		return map[string]any{"layout": layout, "date": date, "checked_at": s.clock(), "stale": false}, nil
	case "time-slots":
		starts, e := s.Provider.StartTimes(ctx, session, q.Seat, date)
		if e != nil {
			return nil, e
		}
		startOptions := []any{}
		for _, v := range starts {
			value := v.ID
			if value != "now" {
				m, e := strconv.Atoi(value)
				if e != nil || m < 0 || m > 1439 {
					continue
				}
				value = domain.HM(m)
			}
			startOptions = append(startOptions, map[string]any{"value": value, "label": v.Value})
		}
		endOptions := []any{}
		if q.Start != "" {
			start := q.Start
			if start != "now" {
				m, e := domain.ParseHM(start, false)
				if e != nil {
					return nil, e
				}
				start = strconv.Itoa(m)
			} else {
				today, e := s.libraryDate(ctx, user, "")
				if e != nil {
					return nil, e
				}
				if date != today {
					return nil, domain.Invalid("未来日期不允许 now")
				}
			}
			valid := false
			for _, v := range starts {
				if v.ID == start {
					valid = true
				}
			}
			if !valid {
				return nil, slotGone()
			}
			ends, e := s.Provider.EndTimes(ctx, session, q.Seat, date, start)
			if e != nil {
				return nil, e
			}
			for _, v := range ends {
				m, e := strconv.Atoi(v.ID)
				if e != nil || m < 0 || m > 1440 {
					continue
				}
				endOptions = append(endOptions, map[string]any{"value": domain.HM(m), "label": v.Value})
			}
		}
		return map[string]any{"date": date, "seat_id": q.Seat, "start_options": startOptions, "end_options": endOptions, "checked_at": s.clock(), "stale": false}, nil
	case "seats", "availability":
		begin, e := domain.ParseHM(q.Start, false)
		if e != nil {
			return nil, e
		}
		end := begin + q.Duration
		if operation == "seats" {
			end, e = domain.ParseHM(q.End, true)
			if e != nil {
				return nil, e
			}
		}
		if end <= begin || end > 1440 || end-begin < 60 || end-begin > 360 {
			return nil, domain.Invalid("查询窗口须为当天 60–360 分钟")
		}
		seats, e := s.Provider.SearchSeats(ctx, session, date, begin, end, q.Building, q.Room)
		if e != nil {
			return nil, e
		}
		sort.Slice(seats, func(i, j int) bool { return seats[i].ID < seats[j].ID })
		if operation == "availability" {
			counts := map[string]int{}
			for _, seat := range seats {
				counts[seat.RoomID]++
			}
			items := []libraryItem{}
			for _, room := range filters.Rooms {
				if q.Room != "" && room.ID != q.Room || q.Building != "" && room.BuildingID != q.Building {
					continue
				}
				items = append(items, libraryItem{room.ID, map[string]any{"room_id": room.ID, "room_name": room.Name, "building_id": room.BuildingID, "available_seats": counts[room.ID]}})
			}
			q.Date = date
			page, e := s.libraryPage(user, accountID, operation, q, items, s.clock())
			page["date"], page["start_time"], page["end_time"] = date, q.Start, domain.HM(end)
			return page, e
		}
		items := []libraryItem{}
		for _, seat := range seats {
			items = append(items, libraryItem{seat.ID, seat})
		}
		q.Date = date
		page, e := s.libraryPage(user, accountID, operation, q, items, s.clock())
		page["date"], page["start_time"], page["end_time"] = date, q.Start, q.End
		return page, e
	}
	return nil, domain.NotFound()
}

type libraryItem struct {
	ID    string
	Value any
}

func (s *Service) libraryPage(user, account, operation string, q LibraryQuery, values []libraryItem, checked time.Time) (map[string]any, error) {
	page := map[string]any{"items": []any{}, "next_cursor": nil, "checked_at": checked, "stale": false, "timezone": domain.SchoolTimezone}
	if q.Limit < 1 || q.Limit > 100 {
		return page, domain.Invalid("limit 须为 1–100")
	}
	scope := operation + "|" + account + "|" + q.Date + "|" + q.Building + "|" + q.Room + "|" + q.Floor + "|" + q.Start + "|" + q.End + "|" + strconv.Itoa(q.Duration)
	after := ""
	if q.Cursor != "" {
		cursor, e := auth.DecodeCursor(s.Config.FingerprintKey, q.Cursor, user, scope)
		if e != nil {
			return page, e
		}
		after = cursor.ID
	}
	sort.Slice(values, func(i, j int) bool { return values[i].ID < values[j].ID })
	items := []any{}
	seen := map[string]bool{}
	last := ""
	for _, v := range values {
		if v.ID <= after || seen[v.ID] {
			continue
		}
		seen[v.ID] = true
		if len(items) == q.Limit {
			page["next_cursor"] = auth.EncodeCursor(s.Config.FingerprintKey, auth.Cursor{User: user, Scope: scope, ID: last})
			break
		}
		items = append(items, v.Value)
		last = v.ID
	}
	page["items"] = items
	return page, nil
}
func (s *Service) Overview(ctx context.Context, user, accountID, date string) (any, error) {
	date, e := s.libraryDate(ctx, user, date)
	if e != nil {
		return nil, e
	}
	account, e := s.account(ctx, user, accountID, false)
	if e != nil {
		return nil, e
	}
	session, e := s.schoolSession(ctx, account)
	if e != nil {
		return nil, e
	}
	reservations, e := s.SyncReservations(ctx, user, accountID, false)
	if e != nil {
		return nil, e
	}
	filters, e := s.Provider.Filters(ctx, session)
	if e != nil {
		return nil, e
	}
	preferences, e := s.Get(ctx, user, "preferences", user)
	if e != nil {
		return nil, e
	}
	current, future := []domain.Reservation{}, []domain.Reservation{}
	today, e := s.libraryDate(ctx, user, "")
	if e != nil {
		return nil, e
	}
	for _, r := range reservations {
		if r.BookingDate > today {
			future = append(future, r)
		} else {
			current = append(current, r)
		}
	}
	tasks, e := s.List(ctx, user, "tasks", sqlite.ListQuery{Account: accountID}, "", 20, "overview-tasks")
	if e != nil {
		return nil, e
	}
	events, e := s.DB.Events(ctx, user, sqlite.EventQuery{Account: accountID, Limit: 20})
	if e != nil {
		return nil, e
	}
	return map[string]any{"date": date, "current_reservations": current, "future_reservations": future, "default_preferences": preferences, "available_dates": filters.Dates, "tasks": tasks.Items, "recent_events": events, "checked_at": s.clock(), "stale": false}, nil
}

func (s *Service) Capabilities() any {
	modes := []string{"manual"}
	if s.Solver.Available() {
		modes = append(modes, "auto")
	}
	return map[string]any{"api_version": "v1", "verification_modes": modes, "notifications": map[string]bool{"in_app": true, "sse": true, "native_push": false}, "limits": map[string]any{"min_duration_minutes": 60, "max_duration_minutes": 360, "max_task_window_seconds": int(s.Config.MaxTaskWindow / time.Second), "max_targets": 20, "max_captcha_count": 3, "max_page_size": 100}, "event_types": EventTypes}
}
func (s *Service) ProviderInfo(id string) (any, error) {
	if id != "lnu" {
		return nil, domain.NotFound()
	}
	return map[string]any{"id": "lnu", "name": "辽宁大学图书馆", "capabilities": map[string]any{"login_captcha": true, "booking_captcha": true, "reservation_actions": []string{"check-in", "leave", "return", "stop", "cancel"}}, "validation_scope": map[string]string{"protocol": "依据现有 Node 实测协议迁移；Go 使用模拟学校服务验证", "auto_login": "既有项目记录仅验证 1 张新图、1 次真实自动登录", "auto_booking": "尚未进行 Go 自动预约的真实学校验收", "multiword_captcha": "有生产定位算法和合成测试；尚无学校多字实测"}}, nil
}
