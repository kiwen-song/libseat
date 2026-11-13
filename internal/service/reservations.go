package service

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"strings"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

func (s *Service) saveReservations(ctx context.Context, user string, account domain.ProviderAccount, values []domain.Reservation) ([]domain.Reservation, error) {
	out := []domain.Reservation{}
	e := s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		current, e := tx.Account(ctx, account.ID, user)
		if e != nil {
			return e
		}
		if current.Deleted || current.Generation != account.Generation {
			return domain.Conflict("学校会话已变化，旧查询不覆盖新快照")
		}
		for _, value := range values {
			value, e = s.upsertReservation(ctx, tx, user, account, value)
			if e != nil {
				return e
			}
			out = append(out, value)
		}
		return nil
	})
	return out, e
}

func (s *Service) upsertReservation(ctx context.Context, tx *sqlite.Tx, user string, account domain.ProviderAccount, value domain.Reservation) (domain.Reservation, error) {
	if value.UpstreamReservationID == "" {
		return value, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校预约缺少真实编号")
	}
	var id string
	e := tx.Row(ctx, "SELECT id FROM reservations WHERE account_id=? AND upstream_id=? AND user_id=?", account.ID, value.UpstreamReservationID, user).Scan(&id)
	if e != nil && !isSQLNoRows(e) {
		return value, e
	}
	value.ProviderAccountID = account.ID
	value.SyncedAt = s.clock()
	value.SyncState = "synced"
	changed := id == ""
	if id == "" {
		value.ID = auth.ID("rsv_")
		value.CreatedAt = s.clock()
		r := sqlite.NewRecord("reservations", value.ID, user, account.ID, value.Status, value, s.clock())
		r.Generation = account.Generation
		r.UpstreamID = value.UpstreamReservationID
		if e = tx.Insert(ctx, &r); e != nil {
			return value, e
		}
	} else {
		r, e := tx.Get(ctx, "reservations", id, user)
		if e != nil {
			return value, e
		}
		var old domain.Reservation
		if e = r.Decode(&old); e != nil {
			return value, e
		}
		value.ID = id
		value.CreatedAt = r.CreatedAt
		if value.SeatID == "" {
			value.SeatID = old.SeatID
		}
		if value.RoomID == "" {
			value.RoomID = old.RoomID
		}
		if value.BuildingID == "" {
			value.BuildingID = old.BuildingID
		}
		if value.RoomName == "" {
			value.RoomName = old.RoomName
		}
		if value.BuildingName == "" {
			value.BuildingName = old.BuildingName
		}
		if value.SeatName == "" {
			value.SeatName = old.SeatName
		}
		changed = old.Status != value.Status || old.StartTime != value.StartTime || old.EndTime != value.EndTime
		r.Status = value.Status
		r.Generation = account.Generation
		r.Set(value)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return value, e
		}
	}
	if changed {
		e = s.emit(ctx, tx, user, account.ID, "", value.ID, "reservation.updated", map[string]any{"reservation_id": value.ID, "status": value.Status})
	}
	return value, e
}
func (s *Service) SyncReservations(ctx context.Context, user, accountID string, history bool) ([]domain.Reservation, error) {
	account, e := s.account(ctx, user, accountID, false)
	if e != nil {
		return nil, e
	}
	session, e := s.schoolSession(ctx, account)
	if e != nil {
		return nil, e
	}
	values, e := s.Provider.Reservations(ctx, session)
	if e != nil {
		return nil, e
	}
	if history {
		seen := map[string]bool{}
		for _, v := range values {
			seen[v.UpstreamReservationID] = true
		}
		complete := false
		pages := map[string]bool{}
		for page := 1; page <= 20; page++ {
			rows, e := s.Provider.History(ctx, session, page, 100)
			if e != nil {
				return nil, e
			}
			hash := sha256.Sum256(marshal(rows))
			fingerprint := hex.EncodeToString(hash[:])
			if pages[fingerprint] {
				complete = true
				break
			}
			pages[fingerprint] = true
			for _, v := range rows {
				if !seen[v.UpstreamReservationID] {
					seen[v.UpstreamReservationID] = true
					values = append(values, v)
				}
			}
			if len(rows) < 100 {
				complete = true
				break
			}
		}
		if !complete {
			return nil, domain.Err(502, "UPSTREAM_PROTOCOL_ERROR", "学校历史分页超过服务器预算")
		}
	}
	return s.saveReservations(ctx, user, account, values)
}
func (s *Service) SyncReservation(ctx context.Context, user, id string) (domain.Reservation, error) {
	r, e := s.DB.Get(ctx, "reservations", id, user)
	if e != nil {
		return domain.Reservation{}, e
	}
	var original domain.Reservation
	if e = r.Decode(&original); e != nil {
		return original, e
	}
	account, e := s.account(ctx, user, r.AccountID, false)
	if e != nil {
		return original, e
	}
	session, e := s.schoolSession(ctx, account)
	if e != nil {
		return original, e
	}
	values, e := s.readRecentReservations(ctx, session)
	if e != nil {
		return original, e
	}
	for _, v := range values {
		if v.UpstreamReservationID == original.UpstreamReservationID {
			saved, e := s.saveReservations(ctx, user, account, []domain.Reservation{v})
			if e != nil {
				return original, e
			}
			return saved[0], nil
		}
	}
	original.SyncState = "not_found"
	original.AllowedActions = []string{}
	e = s.DB.Transaction(ctx, func(tx *sqlite.Tx) error {
		current, e := tx.Get(ctx, "reservations", id, user)
		if e != nil {
			return e
		}
		var v domain.Reservation
		current.Decode(&v)
		v.SyncState = "not_found"
		v.AllowedActions = []string{}
		current.Set(v)
		return tx.Update(ctx, &current, s.clock())
	})
	return original, e
}
func (s *Service) readRecentReservations(ctx context.Context, session domain.SchoolSession) ([]domain.Reservation, error) {
	values, e := s.Provider.Reservations(ctx, session)
	if e != nil {
		return nil, e
	}
	history, e := s.Provider.History(ctx, session, 1, 100)
	if e != nil {
		return nil, e
	}
	seen := map[string]bool{}
	for _, v := range values {
		seen[v.UpstreamReservationID] = true
	}
	for _, v := range history {
		if !seen[v.UpstreamReservationID] {
			values = append(values, v)
			seen[v.UpstreamReservationID] = true
		}
	}
	return values, nil
}
func contains(values []string, v string) bool {
	for _, item := range values {
		if item == v {
			return true
		}
	}
	return false
}
func (s *Service) CreateReservationOperation(ctx context.Context, c sqlite.Command, id, action string) (any, error) {
	if !contains([]string{"check-in", "return", "leave", "stop", "cancel"}, action) {
		return nil, domain.Invalid("预约动作无效")
	}
	return s.mutate(ctx, c, 202, func(tx *sqlite.Tx) (sqlite.Record, error) {
		reservation, e := tx.Get(ctx, "reservations", id, c.User)
		if e != nil {
			return reservation, e
		}
		var v domain.Reservation
		if e = reservation.Decode(&v); e != nil {
			return reservation, e
		}
		if !contains(v.AllowedActions, action) || v.SyncState != "synced" {
			return reservation, domain.Conflict("预约当前状态不允许该动作，请先同步")
		}
		a, e := tx.Account(ctx, reservation.AccountID, c.User)
		if e != nil {
			return reservation, e
		}
		if a.Deleted {
			return reservation, domain.NotFound()
		}
		now := s.clock()
		op := domain.ReservationOperation{ID: auth.ID("rop_"), ReservationID: id, Action: action, Status: "queued", Result: "", CreatedAt: now, UpdatedAt: now}
		r := sqlite.NewRecord("reservation_operations", op.ID, c.User, reservation.AccountID, "queued", op, now)
		r.ParentID = id
		r.Generation = a.Generation
		r.NextAt = &now
		if e = tx.ReserveAccount(ctx, r.AccountID, r.Kind, r.ID); e != nil {
			return r, e
		}
		if e = tx.Insert(ctx, &r); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, r.AccountID, "", op.ID, "reservation.operation_created", map[string]any{"operation_id": op.ID, "reservation_id": id, "action": action})
	})
}

func matchReservation(actual domain.Actual, v domain.Reservation, data executionData) bool {
	if v.BookingDate != actual.BookingDate || v.UpstreamReservationID == "" || contains(data.BaselineIDs, v.UpstreamReservationID) {
		return false
	}
	if actual.SeatID != "" && v.SeatID != "" {
		if actual.SeatID != v.SeatID {
			return false
		}
	} else {
		if strings.TrimSpace(v.SeatName) != strings.TrimSpace(actual.SeatName) || v.RoomName != actual.RoomName || v.BuildingName != actual.BuildingName {
			return false
		}
		if v.RoomID != "" && v.RoomID != actual.RoomID {
			return false
		}
	}
	if v.BuildingID != "" && v.BuildingID != actual.BuildingID || v.RoomID != "" && v.RoomID != actual.RoomID {
		return false
	}
	begin, e := domain.ParseHM(v.StartTime, false)
	if e != nil {
		return false
	}
	finish, e := domain.ParseHM(v.EndTime, true)
	if e != nil || finish != actual.EndMinutes {
		return false
	}
	expected := actual.StartMinutes
	if data.StartValue == "-1" && data.SubmittedAt != nil {
		loc, _ := time.LoadLocation(domain.SchoolTimezone)
		at := data.SubmittedAt.In(loc)
		expected = at.Hour()*60 + at.Minute()
		return begin >= expected && begin <= expected+1
	}
	return begin == expected
}

func expectedActionStatus(action string) string {
	switch action {
	case "check-in", "return":
		return "in_use"
	case "leave":
		return "away"
	case "stop":
		return "completed"
	case "cancel":
		return "cancelled"
	}
	return "unknown"
}

func (s *Service) attachMatchedReservation(ctx context.Context, account domain.ProviderAccount, actual domain.Actual, v domain.Reservation) (domain.Reservation, error) {
	if v.SeatID == "" {
		v.SeatID = actual.SeatID
	}
	if v.RoomID == "" {
		v.RoomID = actual.RoomID
	}
	if v.BuildingID == "" {
		v.BuildingID = actual.BuildingID
	}
	if v.RoomName == "" {
		v.RoomName = actual.RoomName
	}
	if v.BuildingName == "" {
		v.BuildingName = actual.BuildingName
	}
	rows, e := s.saveReservations(ctx, account.UserID, account, []domain.Reservation{v})
	if e != nil {
		return domain.Reservation{}, e
	}
	return rows[0], nil
}

type ledgerSnapshot struct {
	Actual                domain.Actual `json:"actual"`
	Data                  executionData `json:"data"`
	UpstreamReservationID string        `json:"upstream_reservation_id,omitempty"`
	Action                string        `json:"action,omitempty"`
}
