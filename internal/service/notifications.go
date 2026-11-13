package service

import (
	"context"
	"strings"
	"time"

	"libseat/backend/internal/auth"
	"libseat/backend/internal/domain"
	"libseat/backend/internal/repository/sqlite"
)

var EventTypes = []string{
	"task.created", "task.started", "task.updated", "task.paused", "task.resumed", "task.pause_requested", "task.cancel_requested", "task.retry_scheduled", "task.succeeded", "task.failed", "task.cancelled", "task.expired",
	"booking.created", "booking.challenge_required", "booking.answer_received", "booking.confirming", "booking.result_uncertain", "booking.succeeded", "booking.failed", "booking.expired", "booking.cancelled",
	"reservation.updated", "reservation.operation_created", "reservation.operation_confirming", "reservation.operation_uncertain", "reservation.operation_succeeded", "reservation.operation_failed",
	"provider.session_refreshed", "provider.session_expired", "provider.credentials_removed", "provider.account_removed", "user.updated", "preferences.updated", "schedule.created", "schedule.updated", "schedule.deleted", "schedule.skipped", "device.updated",
}

func validPush(v string) bool { return v == "none" || v == "apns" || v == "fcm" }
func (s *Service) setPushCredential(ctx context.Context, tx *sqlite.Tx, user, id, token string) error {
	if len(token) > 4096 {
		return domain.Invalid("push_token 过长")
	}
	if token == "" {
		_, e := tx.Exec(ctx, "DELETE FROM device_credentials WHERE device_id=?", id)
		return e
	}
	b, e := s.Cipher.Seal(token, auth.AAD(user, id, "notification", "push_token"))
	if e != nil {
		return e
	}
	_, e = tx.Exec(ctx, "INSERT INTO device_credentials(device_id,key_id,nonce,ciphertext) VALUES(?,?,?,?) ON CONFLICT(device_id) DO UPDATE SET key_id=excluded.key_id,nonce=excluded.nonce,ciphertext=excluded.ciphertext", id, b.KeyID, b.Nonce, b.Ciphertext)
	return e
}
func (s *Service) CreateDevice(ctx context.Context, c sqlite.Command, in DeviceCreate) (any, error) {
	if in.InstallationID == "" || len(in.InstallationID) > 128 || !validPlatform(in.Platform) || !validPush(in.PushProvider) {
		return nil, domain.Invalid("设备安装标识、平台或推送类型无效")
	}
	if in.PushProvider == "none" && in.PushToken != "" {
		return nil, domain.Invalid("none 推送类型不能携带凭证")
	}
	return s.mutate(ctx, c, 201, func(tx *sqlite.Tx) (sqlite.Record, error) {
		var id string
		e := tx.Row(ctx, "SELECT id FROM devices WHERE user_id=? AND upstream_id=?", c.User, in.InstallationID).Scan(&id)
		if e != nil && !isSQLNoRows(e) {
			return sqlite.Record{}, e
		}
		now := s.clock()
		enabled := true
		if in.Enabled != nil {
			enabled = *in.Enabled
		}
		v := domain.Device{ID: id, InstallationID: in.InstallationID, Platform: in.Platform, PushProvider: in.PushProvider, Enabled: enabled, CreatedAt: now, PushConfigured: false}
		var r sqlite.Record
		if id == "" {
			v.ID = auth.ID("dev_")
			r = sqlite.NewRecord("devices", v.ID, c.User, "", "active", v, now)
			r.UpstreamID = in.InstallationID
			if e = tx.Insert(ctx, &r); e != nil {
				return r, e
			}
		} else {
			r, e = tx.Get(ctx, "devices", id, c.User)
			if e != nil {
				return r, e
			}
			v.CreatedAt = r.CreatedAt
			r.Status = "active"
			r.Set(v)
			if e = tx.Update(ctx, &r, now); e != nil {
				return r, e
			}
		}
		if e = s.setPushCredential(ctx, tx, c.User, v.ID, in.PushToken); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, "", "", v.ID, "device.updated", map[string]any{"device_id": v.ID, "native_push_enabled": false})
	})
}
func (s *Service) PatchDevice(ctx context.Context, c sqlite.Command, id string, in DevicePatch) (any, error) {
	return s.mutate(ctx, c, 200, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r, e := tx.Get(ctx, "devices", id, c.User)
		if e != nil {
			return r, e
		}
		var v domain.Device
		if e = r.Decode(&v); e != nil {
			return r, e
		}
		if v.Deleted {
			return r, domain.NotFound()
		}
		if in.PushProvider != nil {
			if !validPush(*in.PushProvider) {
				return r, domain.Invalid("推送类型无效")
			}
			v.PushProvider = *in.PushProvider
		}
		if in.Enabled != nil {
			v.Enabled = *in.Enabled
		}
		if in.PushToken != nil {
			if v.PushProvider == "none" && *in.PushToken != "" {
				return r, domain.Invalid("none 推送类型不能携带凭证")
			}
			if e = s.setPushCredential(ctx, tx, c.User, id, *in.PushToken); e != nil {
				return r, e
			}
		}
		if v.PushProvider == "none" {
			if e = s.setPushCredential(ctx, tx, c.User, id, ""); e != nil {
				return r, e
			}
		}
		v.PushConfigured = false
		r.Set(v)
		if e = tx.Update(ctx, &r, s.clock()); e != nil {
			return r, e
		}
		return r, s.emit(ctx, tx, c.User, "", "", id, "device.updated", map[string]any{"device_id": id, "native_push_enabled": false})
	})
}
func (s *Service) DeleteDevice(ctx context.Context, c sqlite.Command, id string) (any, error) {
	return s.mutate(ctx, c, 200, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r, e := tx.Get(ctx, "devices", id, c.User)
		if e != nil {
			return r, e
		}
		var v domain.Device
		if e = r.Decode(&v); e != nil {
			return r, e
		}
		if v.Deleted {
			return r, nil
		}
		v.Deleted = true
		v.Enabled = false
		v.PushConfigured = false
		r.Status = "deleted"
		r.Set(v)
		if e = s.setPushCredential(ctx, tx, c.User, id, ""); e != nil {
			return r, e
		}
		e = tx.Update(ctx, &r, s.clock())
		return r, e
	})
}
func (s *Service) PutNotificationPreferences(ctx context.Context, c sqlite.Command, revision int64, in NotificationPreferencesInput) (any, error) {
	if in.EventTypes == nil || len(in.EventTypes) > 50 {
		return nil, domain.Invalid("event_types 须为数组，最多 50 项")
	}
	for _, v := range in.EventTypes {
		if !contains(EventTypes, v) {
			return nil, domain.Invalid("未知通知事件类型")
		}
	}
	if in.Timezone == "" {
		in.Timezone = s.Config.Timezone
	}
	if _, e := time.LoadLocation(in.Timezone); e != nil {
		return nil, domain.Invalid("timezone 无效")
	}
	if (in.QuietStart == nil) != (in.QuietEnd == nil) {
		return nil, domain.Invalid("安静时间须同时提供起止或同时为 null")
	}
	if in.QuietStart != nil {
		if _, e := domain.ParseHM(*in.QuietStart, false); e != nil {
			return nil, e
		}
		if _, e := domain.ParseHM(*in.QuietEnd, false); e != nil {
			return nil, e
		}
	}
	return s.mutate(ctx, c, 200, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r, e := tx.Get(ctx, "notification_preferences", c.User, c.User)
		if e != nil {
			return r, e
		}
		if e = domain.Revision(r.Revision, revision); e != nil {
			return r, e
		}
		r.Set(domain.NotificationPreferences{Revision: r.Revision, EventTypes: in.EventTypes, QuietStart: in.QuietStart, QuietEnd: in.QuietEnd, Timezone: in.Timezone})
		e = tx.Update(ctx, &r, s.clock())
		return r, e
	})
}
func (s *Service) ReadNotification(ctx context.Context, c sqlite.Command, id string) (any, error) {
	return s.mutate(ctx, c, 200, func(tx *sqlite.Tx) (sqlite.Record, error) {
		r, e := tx.Get(ctx, "notifications", id, c.User)
		if e != nil {
			return r, e
		}
		var v domain.Notification
		if e = r.Decode(&v); e != nil {
			return r, e
		}
		if v.Read {
			return r, nil
		}
		v.Read = true
		r.Status = "read"
		r.Set(v)
		e = tx.Update(ctx, &r, s.clock())
		return r, e
	})
}
func (s *Service) ReadAllNotifications(ctx context.Context, c sqlite.Command, in ReadAllInput) (any, error) {
	if strings.TrimSpace(in.ThroughEventID) == "" {
		return nil, domain.Invalid("through_event_id 必填")
	}
	sequence, _, e := s.DB.EventPosition(ctx, c.User, in.ThroughEventID)
	if e != nil {
		return nil, e
	}
	return s.plainMutation(ctx, c, 200, func(tx *sqlite.Tx) (any, error) {
		r, e := tx.Exec(ctx, "UPDATE notifications SET status='read',revision=revision+1,updated_at=?,data=json_set(data,'$.read',json('true')) WHERE user_id=? AND status='unread' AND upstream_id IN (SELECT id FROM event_positions WHERE user_id=? AND seq<=?)", s.clock().UnixMilli(), c.User, c.User, sequence)
		if e != nil {
			return nil, e
		}
		n, _ := r.RowsAffected()
		return map[string]any{"marked_read": n, "through_event_id": in.ThroughEventID}, nil
	})
}
