// Package provider defines the small shared transport boundary. School-specific
// protocol remains in its adapters.
package provider

import "context"

type beforeSendKey struct{}

// WithBeforeSend installs a final durable safety check after admission and
// throttling, immediately before a school side effect reaches the transport.
func WithBeforeSend(ctx context.Context, check func(context.Context) error) context.Context {
	return context.WithValue(ctx, beforeSendKey{}, check)
}

func BeforeSend(ctx context.Context) error {
	if check, ok := ctx.Value(beforeSendKey{}).(func(context.Context) error); ok {
		return check(ctx)
	}
	return nil
}
