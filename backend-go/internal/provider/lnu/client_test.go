package lnu_test

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/provider/lnu"
)

func client(t *testing.T, h http.HandlerFunc) *lnu.Client {
	t.Helper()
	server := httptest.NewServer(h)
	t.Cleanup(server.Close)
	c, e := lnu.New(lnu.Options{BaseURL: server.URL, HMACSecret: "synthetic-signing-key", AESKey: "server_date_time", AESIV: "client_date_time", Timeout: time.Second})
	if e != nil {
		t.Fatal(e)
	}
	return c
}
func TestNodeAESAndHMACVectors(t *testing.T) {
	v, e := lnu.Encrypt("测试 student & pwd", "server_date_time", "client_date_time")
	if e != nil || v != "yDiWJV3CaxKXrzEk4rj9eV4oeNVxgliwufPSimAlKrA=" {
		t.Fatal(v, e)
	}
	v = lnu.Signature("synthetic-signing-key", "123e4567-e89b-42d3-a456-426614174000", 1794009600123, "post")
	if v != "b4de9fbb5ea71c46a5804a479de22046a67e3294173987c6579c48a95e466f73" {
		t.Fatal(v)
	}
}
func TestBusinessSuccessFormsAndNull(t *testing.T) {
	for _, status := range []any{"success", true, "OK"} {
		t.Run("success", func(t *testing.T) {
			c := client(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Header.Get("Authorization") != "school-token" || r.URL.Query().Get("token") != "school-token" {
					t.Error("missing token header/query")
				}
				date := r.Header.Get("X-request-date")
				if date == "" || r.Header.Get("X-hmac-request-key") == "" {
					t.Error("missing signature")
				}
				json.NewEncoder(w).Encode(map[string]any{"status": status, "data": nil, "code": 0})
			})
			values, e := c.Reservations(context.Background(), domain.SchoolSession{Token: "school-token"})
			if e != nil || values == nil || len(values) != 0 {
				t.Fatal(values, e)
			}
		})
	}
}
func TestErrorsAreTypedAndRedacted(t *testing.T) {
	for _, test := range []struct {
		body   string
		status int
		code   string
	}{{`{"status":"fail","code":12}`, 200, "SCHOOL_AUTH_FAILED"}, {`{"status":"fail","code":"20"}`, 200, "UPSTREAM_SIGNATURE_ERROR"}, {`<html>password=synthetic-token</html>`, 200, "UPSTREAM_PROTOCOL_ERROR"}, {`not json`, 401, "SCHOOL_AUTH_FAILED"}} {
		t.Run(test.code, func(t *testing.T) {
			c := client(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(test.status); w.Write([]byte(test.body)) })
			_, e := c.Reservations(context.Background(), domain.SchoolSession{Token: "synthetic-token"})
			if e == nil || domain.SafeError(e).Code != test.code || strings.Contains(e.Error(), "synthetic-token") {
				t.Fatal(e)
			}
		})
	}
}
func TestGETSideEffectIsSentOnceEvenAfterLostResponse(t *testing.T) {
	var calls atomic.Int32
	c := client(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		conn, _, _ := w.(http.Hijacker).Hijack()
		conn.Close()
	})
	e := c.Action(context.Background(), domain.SchoolSession{Token: "school-token"}, "id", "cancel")
	if e == nil || calls.Load() != 1 || domain.SafeError(e).Rejected {
		t.Fatal(calls.Load(), e)
	}
}

func TestHistoryAliasesIdentifyCancelledSeat(t *testing.T) {
	cases := []struct {
		location, room, seat, building string
	}{
		{"崇山校区图书馆3层三楼理科书库117号", "三楼理科书库", "117", "崇山校区图书馆"},
		{"崇山校区图书馆2层二楼书库北9号", "二楼书库北", "9", "崇山校区图书馆"},
		{"崇山校区图书馆3层三楼理科书库，座位号 64", "三楼理科书库", "64", "崇山校区图书馆"},
		{"蒲河校区图书馆5层5楼阅览室, 座位号 9", "5楼阅览室", "9", "蒲河校区图书馆"},
		{"蒲河校区图书馆7层70464号", "704", "64", "蒲河校区图书馆"},
		{"蒲河校区图书馆7层706117号", "706", "117", "蒲河校区图书馆"},
		{"蒲河校区图书馆7层7089号", "708", "9", "蒲河校区图书馆"},
		{"崇山校区图书馆三楼理科书库117号", "三楼理科书库", "117", "崇山校区图书馆"},
		{"崇山校区图书馆3层新增阅览室117号", "新增阅览室", "117", "崇山校区图书馆"},
	}
	for _, tc := range cases {
		for _, status := range []string{"CANCEL", "已取消"} {
			t.Run(status+"/"+tc.location, func(t *testing.T) {
				c := client(t, func(w http.ResponseWriter, r *http.Request) {
					if r.URL.Path != "/rest/v2/history/1/30" {
						t.Errorf("unexpected path: %s", r.URL.Path)
					}
					json.NewEncoder(w).Encode(map[string]any{
						"status": "success", "code": 0,
						"data": map[string]any{"reservations": []map[string]any{{
							"id": 75, "date": "2026-11-7", "begin": 540, "end": 660,
							"stat": status, "loc": tc.location,
						}}},
					})
				})
				values, err := c.History(context.Background(), domain.SchoolSession{Token: "school-token"}, 1, 30)
				if err != nil || len(values) != 1 {
					t.Fatalf("history = %v, %v", values, err)
				}
				r := values[0]
				if r.UpstreamReservationID != "75" || r.BookingDate != "2026-11-07" || r.Status != "cancelled" || r.SeatName != tc.seat || r.RoomName != tc.room || r.BuildingName != tc.building || r.StartTime != "09:00" || r.EndTime != "11:00" || len(r.AllowedActions) != 0 {
					t.Fatalf("aliases not normalized: %+v", r)
				}
			})
		}
	}
}
func TestRedirectCannotReachOtherOrigin(t *testing.T) {
	var hit atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { hit.Add(1) }))
	defer target.Close()
	c := client(t, func(w http.ResponseWriter, r *http.Request) { http.Redirect(w, r, target.URL, 302) })
	_, e := c.Reservations(context.Background(), domain.SchoolSession{})
	if e == nil || hit.Load() != 0 {
		t.Fatal(e, hit.Load())
	}
}
func TestSearchPaginationRepeatsAndStringIDs(t *testing.T) {
	var pages atomic.Int32
	c := client(t, func(w http.ResponseWriter, r *http.Request) {
		pages.Add(1)
		if r.URL.Query().Get("roomId") != "29" {
			t.Error("room filter missing")
		}
		values := []map[string]any{}
		for i := 0; i < 300; i++ {
			values = append(values, map[string]any{"id": i, "name": "seat", "type": "seat", "enabled": true})
		}
		json.NewEncoder(w).Encode(map[string]any{"status": true, "data": map[string]any{"seats": values}})
	})
	v, e := c.SearchSeats(context.Background(), domain.SchoolSession{}, "2026-11-07", 480, 660, "2", "29")
	if e != nil || len(v) != 300 || pages.Load() != 2 || v[0].ID != "0" {
		t.Fatal(len(v), pages.Load(), e)
	}
}
