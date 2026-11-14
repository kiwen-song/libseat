package httpapi_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"libseat/backend/internal/service"
	"libseat/backend/internal/testutil"
)

// TestAppIntegrationTranscript walks the unattended App flow end to end against
// the simulated school: login → task → worker execution → confirmed
// reservation → events → refresh → logout. With LIBSEAT_WRITE_TRANSCRIPT=1 it
// also writes docs/app-integration-transcript.md with secrets redacted.
func TestAppIntegrationTranscript(t *testing.T) {
	x, _ := newHarness(t)
	var doc strings.Builder
	secrets := map[string]string{}
	redact := func(s string) string {
		for value, label := range secrets {
			s = strings.ReplaceAll(s, value, label)
		}
		return strings.ReplaceAll(s, `"password": "pw"`, `"password": "<school-password>"`)
	}
	step := 0
	send := func(title, method, path string, input any, headers map[string]string, want int) map[string]any {
		t.Helper()
		var body []byte
		if input != nil {
			body, _ = json.Marshal(input)
		}
		req := httptest.NewRequest(method, path, bytes.NewReader(body))
		if input != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		if x.access != "" {
			req.Header.Set("Authorization", "Bearer "+x.access)
		}
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		rr := httptest.NewRecorder()
		x.h.ServeHTTP(rr, req)
		if rr.Code != want {
			t.Fatalf("%s %s: status %d %s", method, path, rr.Code, rr.Body.String())
		}
		var out map[string]any
		if e := json.Unmarshal(rr.Body.Bytes(), &out); e != nil {
			t.Fatal(e)
		}
		raw := rr.Body.String()
		for _, leaked := range []string{"synthetic-signing-key", `"password"`, "school-"} {
			if strings.Contains(raw, leaked) {
				t.Fatalf("secret leaked in %s", path)
			}
		}
		if data, ok := out["data"].(map[string]any); ok {
			for _, k := range []string{"access_token", "refresh_token", "ticket"} {
				if v, ok := data[k].(string); ok && v != "" {
					secrets[v] = "<" + strings.ReplaceAll(k, "_", "-") + ">"
				}
			}
		}
		step++
		fmt.Fprintf(&doc, "\n### %d. %s\n\n```http\n%s %s\n", step, title, method, path)
		if x.access != "" {
			doc.WriteString("Authorization: Bearer <access-token>\n")
		}
		for _, k := range []string{"Idempotency-Key", "If-Match"} {
			if v, ok := headers[k]; ok {
				fmt.Fprintf(&doc, "%s: %s\n", k, v)
			}
		}
		if input != nil {
			pretty, _ := json.MarshalIndent(input, "", "  ")
			fmt.Fprintf(&doc, "Content-Type: application/json\n\n%s\n", redact(string(pretty)))
		}
		doc.WriteString("```\n\n")
		replayed := ""
		if rr.Header().Get("Idempotency-Replayed") == "true" {
			replayed = "Idempotency-Replayed: true\n"
		}
		var pretty bytes.Buffer
		json.Indent(&pretty, rr.Body.Bytes(), "", "  ")
		fmt.Fprintf(&doc, "```http\nHTTP/1.1 %d\n%s\n%s\n```\n", rr.Code, replayed, redact(pretty.String()))
		return out
	}
	data := func(v map[string]any) map[string]any { return v["data"].(map[string]any) }

	send("能力探测（公开）", "GET", "/api/v1/capabilities", nil, nil, 200)
	in := loginInput("reader")
	login := data(send("学校账号登录，自动识别登录验证码，并授权加密保存凭证", "POST", "/api/v1/auth/login", in, nil, 200))
	x.access = login["access_token"].(string)
	account := login["provider_account"].(map[string]any)["id"].(string)
	send("读取开放日期与房间", "GET", "/api/v1/provider-accounts/"+account+"/library/filters", nil, nil, 200)

	task := testutil.TaskInput(account, x.s.Now())
	task.ClientReference = "app-local-1"
	created := data(send("晚上下达明早的自动任务（返回前已持久化）", "POST", "/api/v1/tasks", task, map[string]string{"Idempotency-Key": "task-2026-11-07-a"}, 201))
	taskID := created["id"].(string)
	send("网络重试：同一 Idempotency-Key 重放，不会产生第二个任务", "POST", "/api/v1/tasks", task, map[string]string{"Idempotency-Key": "task-2026-11-07-a"}, 201)

	// The worker runs on the server; the App may be offline here.
	x.execute("tasks", taskID)
	doc.WriteString("\n> 此时 App 可以退出。服务器 worker 在 `run_at` 后领取任务：登录检查 → 查询座位 → 自动识别预约验证码 → 写 ledger → 提交 → 在学校预约列表核验。\n")

	final := data(send("App 回到前台：查询任务结果", "GET", "/api/v1/tasks/"+taskID, nil, nil, 200))
	if final["status"] != "succeeded" || final["reservation_id"] == nil {
		t.Fatalf("task did not succeed: %v", final)
	}
	send("查询学校核验后的预约", "GET", "/api/v1/reservations/"+final["reservation_id"].(string), nil, nil, 200)
	send("断线补偿：按游标读取持久化事件", "GET", "/api/v1/event-log?task_id="+taskID+"&limit=5", nil, nil, 200)
	send("为 SSE 换取一次性票据（无法设置 Authorization 的客户端）", "POST", "/api/v1/events/tickets", nil, nil, 201)

	access := x.access
	x.access = ""
	refreshed := data(send("access 过期：一次性轮换 refresh", "POST", "/api/v1/auth/refresh", service.RefreshInput{RefreshToken: login["refresh_token"].(string)}, nil, 200))
	if refreshed["access_token"] == access {
		t.Fatal("access token not rotated")
	}
	x.access = refreshed["access_token"].(string)
	send("退出当前设备（立即失效）", "POST", "/api/v1/auth/logout", nil, nil, 200)
	send("退出后旧 access 不可用", "GET", "/api/v1/me", nil, nil, 401)

	if os.Getenv("LIBSEAT_WRITE_TRANSCRIPT") == "1" {
		header := "<!-- 由 LIBSEAT_WRITE_TRANSCRIPT=1 go test ./internal/httpapi -run TestAppIntegrationTranscript 生成。 -->\n\n" +
			"# App 对接完整请求/响应记录\n\n" +
			"以下请求与响应由真实 Go HTTP 路由、service、SQLite 和 LNU provider 协议代码产生；上游是 `internal/testutil` 的**模拟学校服务**，时钟固定为测试时钟，OCR 为模拟识别结果。" +
			"token 已替换为占位符，ID 每次生成都会不同。它说明调用顺序与字段形状，不代表真实学校的数据或已完成真实学校验收。\n"
		if e := os.WriteFile("../../docs/app-integration-transcript.md", []byte(header+doc.String()), 0o644); e != nil {
			t.Fatal(e)
		}
	}
}
