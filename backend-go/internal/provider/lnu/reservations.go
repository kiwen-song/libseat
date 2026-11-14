package lnu

import (
	"context"
	"encoding/json"
	"regexp"
	"strconv"
	"strings"
	"time"

	"libseat/backend/internal/domain"
)

var locationPattern = regexp.MustCompile(`^(.*?图书馆)(?:[0-9]+层)?(.*?)[，,]\s*座位号\s*(.+)$`)
var floorPattern = regexp.MustCompile(`^[0-9]+层`)
var locationPrefixPattern = regexp.MustCompile(`^(.*?图书馆)(?:[0-9]+层)?(.*)$`)

// 已知纯数字房间先匹配，避免把 70464号 错拆成座位 70464。
var compactSeatPattern = regexp.MustCompile(`^((?:704|706|708)|.*[^0-9])([0-9]+)号$`)

func first(o map[string]json.RawMessage, keys ...string) string {
	for _, k := range keys {
		if v := text(o[k]); v != "" {
			return v
		}
	}
	return ""
}
func normalizeTime(s string) string {
	if _, e := domain.ParseHM(s, true); e == nil {
		return s
	}
	if m, e := strconv.Atoi(s); e == nil && m >= 0 && m <= 1440 {
		return domain.HM(m)
	}
	if t, e := time.Parse(time.RFC3339, s); e == nil {
		loc, _ := time.LoadLocation(domain.SchoolTimezone)
		return t.In(loc).Format("15:04")
	}
	return ""
}
func normalizeDate(s string) string {
	day := strings.FieldsFunc(s, func(r rune) bool { return r == 'T' || r == ' ' })
	if len(day) > 0 {
		for _, layout := range []string{"2006-01-02", "2006-1-2"} {
			if d, err := time.Parse(layout, day[0]); err == nil {
				return d.Format("2006-01-02")
			}
		}
	}
	if len(s) > 10 {
		return s[:10]
	}
	return s
}
func reservationValues(raw json.RawMessage) ([]map[string]json.RawMessage, error) {
	if len(raw) == 0 || string(raw) == "null" {
		return []map[string]json.RawMessage{}, nil
	}
	if raw[0] == '[' {
		return objects(raw)
	}
	o, e := object(raw)
	if e != nil {
		return nil, e
	}
	for _, k := range []string{"reservations", "records", "items", "list"} {
		if v, ok := o[k]; ok {
			return objects(v)
		}
	}
	if text(o["id"]) != "" {
		return []map[string]json.RawMessage{o}, nil
	}
	return nil, protocol()
}
func normalizeReservation(v map[string]json.RawMessage, account string, now time.Time) domain.Reservation {
	r := domain.Reservation{ProviderAccountID: account, UpstreamReservationID: first(v, "id", "reservationId"), BookingDate: first(v, "onDate", "date", "bookingDate"), BuildingID: first(v, "buildingId"), BuildingName: first(v, "buildingName", "building"), RoomID: first(v, "roomId"), RoomName: first(v, "roomName", "room"), SeatID: first(v, "seatId", "seat"), SeatName: first(v, "seatName"), Location: first(v, "location", "loc"), StartTime: normalizeTime(first(v, "begin", "startTime", "start")), EndTime: normalizeTime(first(v, "end", "endTime")), UpstreamStatus: first(v, "status", "state", "stat"), SyncedAt: now.UTC(), SyncState: "synced"}
	r.Timezone = domain.SchoolTimezone
	r.BookingDate = normalizeDate(r.BookingDate)
	match := locationPattern.FindStringSubmatch(r.Location)
	if len(match) != 4 {
		if prefix := locationPrefixPattern.FindStringSubmatch(r.Location); len(prefix) == 3 {
			if seat := compactSeatPattern.FindStringSubmatch(strings.TrimSpace(prefix[2])); len(seat) == 3 {
				match = []string{r.Location, prefix[1], seat[1], seat[2]}
			}
		}
	}
	if len(match) == 4 {
		if r.BuildingName == "" {
			r.BuildingName = match[1]
		}
		if r.RoomName == "" {
			r.RoomName = floorPattern.ReplaceAllString(match[2], "")
		}
		if r.SeatName == "" {
			r.SeatName = strings.TrimSpace(match[3])
		}
	}
	r.Status, r.AllowedActions = domain.ReservationStatus(r.UpstreamStatus)
	for _, p := range []struct {
		key    string
		target **time.Time
	}{{"checkInDeadline", &r.CheckInDeadline}, {"returnDeadline", &r.ReturnDeadline}} {
		if s := text(v[p.key]); s != "" {
			if t, e := time.Parse(time.RFC3339, s); e == nil {
				utc := t.UTC()
				*p.target = &utc
			}
		}
	}
	return r
}
func (c *Client) Reservations(ctx context.Context, s domain.SchoolSession) ([]domain.Reservation, error) {
	b, e := c.data(ctx, "/rest/v2/user/reservations", "GET", s, nil, nil, true, Read)
	if e != nil {
		return nil, e
	}
	values, e := reservationValues(b)
	if e != nil {
		return nil, e
	}
	out := []domain.Reservation{}
	for _, v := range values {
		r := normalizeReservation(v, s.AccountID, c.now())
		if r.UpstreamReservationID == "" {
			return nil, protocol()
		}
		out = append(out, r)
	}
	return out, nil
}
func (c *Client) History(ctx context.Context, s domain.SchoolSession, page, size int) ([]domain.Reservation, error) {
	b, e := c.data(ctx, "/rest/v2/history/"+strconv.Itoa(page)+"/"+strconv.Itoa(size), "GET", s, nil, nil, true, Read)
	if e != nil {
		return nil, e
	}
	values, e := reservationValues(b)
	if e != nil {
		return nil, e
	}
	out := []domain.Reservation{}
	for _, v := range values {
		r := normalizeReservation(v, s.AccountID, c.now())
		if r.UpstreamReservationID == "" {
			return nil, protocol()
		}
		out = append(out, r)
	}
	return out, nil
}
