package notification

import (
	"context"
	"libseat/backend/internal/domain"
)

// Native push is optional. In-app notification delivery is implemented by the
// transactional outbox; this seam allows a configured APNs/FCM adapter later.
// The initial server advertises native_push=false and never reports a send.
type PushAdapter interface {
	Name() string
	Send(context.Context, domain.Device, domain.Notification) error
}
