package domain

import (
	"errors"
	"net/http"
)

// Error contains only safe, client-displayable information. Upstream bodies and
// credential-bearing URLs must never be wrapped into it.
type Error struct {
	Code       string         `json:"code"`
	Message    string         `json:"message"`
	Retryable  bool           `json:"retryable"`
	Details    map[string]any `json:"details,omitempty"`
	HTTPStatus int            `json:"-"`
	Kind       string         `json:"-"`
	Rejected   bool           `json:"-"`
}

func (e *Error) Error() string { return e.Code + ": " + e.Message }

func Err(status int, code, message string) *Error {
	return &Error{HTTPStatus: status, Code: code, Message: message}
}

func Invalid(message string) *Error { return Err(400, "INVALID_ARGUMENT", message) }
func NotFound() *Error              { return Err(404, "RESOURCE_NOT_FOUND", "资源不存在") }
func Busy() *Error {
	return Err(409, "ACCOUNT_BUSY", "此账号有正在执行或等待核验的操作")
}
func Conflict(message string) *Error { return Err(409, "TASK_STATE_CONFLICT", message) }
func Uncertain() *Error {
	return Err(409, "RESULT_UNCERTAIN", "学校操作结果待核验，不能再次提交或丢弃核验")
}

func SafeError(err error) *Error {
	var e *Error
	if errors.As(err, &e) {
		copy := *e
		if e.Details != nil {
			copy.Details = make(map[string]any, len(e.Details))
			for key, value := range e.Details {
				copy.Details[key] = value
			}
		}
		return &copy
	}
	return Err(http.StatusInternalServerError, "INTERNAL_ERROR", "服务暂时无法完成请求")
}

func Revision(actual, expected int64) error {
	if expected < 1 {
		return Err(428, "REVISION_REQUIRED", "请提供 If-Match 版本")
	}
	if actual != expected {
		return Err(412, "REVISION_CONFLICT", "资源已更新，请重新读取")
	}
	return nil
}
