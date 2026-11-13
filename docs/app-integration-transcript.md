<!-- 由 LIBSEAT_WRITE_TRANSCRIPT=1 go test ./internal/httpapi -run TestAppIntegrationTranscript 生成。 -->

# App 对接完整请求/响应记录

以下请求与响应由真实 Go HTTP 路由、service、SQLite 和 LNU provider 协议代码产生；上游是 `internal/testutil` 的**模拟学校服务**，时钟固定为测试时钟，OCR 为模拟识别结果。token 已替换为占位符，ID 每次生成都会不同。它说明调用顺序与字段形状，不代表真实学校的数据或已完成真实学校验收。

### 1. 能力探测（公开）

```http
GET /api/v1/capabilities
```

```http
HTTP/1.1 200

{
  "ok": true,
  "data": {
    "api_version": "v1",
    "event_types": [
      "task.created",
      "task.started",
      "task.updated",
      "task.paused",
      "task.resumed",
      "task.pause_requested",
      "task.cancel_requested",
      "task.retry_scheduled",
      "task.succeeded",
      "task.failed",
      "task.cancelled",
      "task.expired",
      "booking.created",
      "booking.challenge_required",
      "booking.answer_received",
      "booking.confirming",
      "booking.result_uncertain",
      "booking.succeeded",
      "booking.failed",
      "booking.expired",
      "booking.cancelled",
      "reservation.updated",
      "reservation.operation_created",
      "reservation.operation_confirming",
      "reservation.operation_uncertain",
      "reservation.operation_succeeded",
      "reservation.operation_failed",
      "provider.session_refreshed",
      "provider.session_expired",
      "provider.credentials_removed",
      "provider.account_removed",
      "user.updated",
      "preferences.updated",
      "schedule.created",
      "schedule.updated",
      "schedule.deleted",
      "schedule.skipped",
      "device.updated"
    ],
    "limits": {
      "max_captcha_count": 3,
      "max_duration_minutes": 360,
      "max_page_size": 100,
      "max_targets": 20,
      "max_task_window_seconds": 600,
      "min_duration_minutes": 60
    },
    "notifications": {
      "in_app": true,
      "native_push": false,
      "sse": true
    },
    "verification_modes": [
      "manual",
      "auto"
    ]
  },
  "request_id": "req_34ffe74a-f5be-4227-a4bf-a0069f7f777d",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 2. 学校账号登录，自动识别登录验证码，并授权加密保存凭证

```http
POST /api/v1/auth/login
Content-Type: application/json

{
  "provider_id": "lnu",
  "school_username": "reader",
  "password": "<school-password>",
  "remember_credential": true,
  "device": {
    "installation_id": "phone-reader",
    "platform": "android"
  },
  "verification": {
    "mode": "auto"
  }
}
```

```http
HTTP/1.1 200

{
  "ok": true,
  "data": {
    "access_token": "<access-token>",
    "token_type": "Bearer",
    "expires_in": 900,
    "refresh_token": "<refresh-token>",
    "refresh_expires_in": 2592000,
    "user": {
      "id": "usr_1875928b-7f39-455d-bf73-1368d8e5e0d7",
      "display_name": "测试读者",
      "timezone": "Asia/Shanghai",
      "created_at": "2026-11-07T00:00:00Z",
      "revision": 1
    },
    "provider_account": {
      "id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
      "provider_id": "lnu",
      "school_username_masked": "re**er",
      "session_status": "active",
      "credentials_stored": true,
      "auto_login_available": true,
      "session_checked_at": "2026-11-07T00:00:00Z",
      "revision": 1,
      "created_at": "2026-11-07T00:00:00Z",
      "deleted": false
    }
  },
  "request_id": "req_d0b46ce2-83e1-4e27-aec5-3e04a2a58533",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 3. 读取开放日期与房间

```http
GET /api/v1/provider-accounts/acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73/library/filters
Authorization: Bearer <access-token>
```

```http
HTTP/1.1 200

{
  "ok": true,
  "data": {
    "buildings": [
      {
        "id": "2",
        "name": "崇山校区图书馆"
      }
    ],
    "checked_at": "2026-11-07T00:00:00Z",
    "dates": [
      "2026-11-07",
      "2026-11-08"
    ],
    "rooms": [
      {
        "id": "29",
        "name": "三楼理科书库",
        "building_id": "2",
        "floor": 3,
        "max_duration_minutes": 360,
        "statistics": {}
      },
      {
        "id": "30",
        "name": "三楼智慧研修空间",
        "building_id": "2",
        "floor": 3,
        "max_duration_minutes": 360,
        "statistics": {}
      }
    ],
    "stale": false
  },
  "request_id": "req_705f7311-8bee-46de-aaad-491166ad775d",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 4. 晚上下达明早的自动任务（返回前已持久化）

```http
POST /api/v1/tasks
Authorization: Bearer <access-token>
Idempotency-Key: task-2026-11-07-a
Content-Type: application/json

{
  "kind": "reservation",
  "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
  "run_at": "2026-11-07T00:00:00Z",
  "deadline_at": "2026-11-07T00:05:00Z",
  "timezone": "Asia/Shanghai",
  "arrangement": {
    "booking_date": "2026-11-07",
    "start_mode": "fixed",
    "start_time": "08:00",
    "duration_minutes": 180,
    "targets": [
      {
        "building_id": "2",
        "room_id": "29",
        "seat_names": [
          "64"
        ]
      }
    ],
    "fallback": {
      "allow_shorter": false,
      "min_duration_minutes": 60,
      "allow_later_start": false
    }
  },
  "retry_policy": {},
  "client_reference": "app-local-1"
}
```

```http
HTTP/1.1 201

{
  "ok": true,
  "data": {
    "arrangement_snapshot": {
      "booking_date": "2026-11-07",
      "duration_minutes": 180,
      "fallback": {
        "allow_later_start": false,
        "allow_shorter": false,
        "min_duration_minutes": 60
      },
      "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
      "start_mode": "fixed",
      "start_time": "08:00",
      "targets": [
        {
          "building_id": "2",
          "room_id": "29",
          "seat_names": [
            "64"
          ]
        }
      ],
      "timezone": "Asia/Shanghai"
    },
    "attempt_count": 0,
    "booking_attempt_id": null,
    "cancel_requested": false,
    "client_reference": "app-local-1",
    "created_at": "2026-11-07T00:00:00Z",
    "deadline_at": "2026-11-07T00:05:00Z",
    "id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
    "kind": "reservation",
    "last_error": null,
    "login_attempts": 0,
    "next_attempt_at": "2026-11-07T00:00:00Z",
    "pause_requested": false,
    "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
    "reservation_id": null,
    "result_message": "",
    "retry_policy": {
      "max_booking_attempts": 3,
      "max_captcha_refreshes_per_attempt": 3,
      "max_login_attempts": 1,
      "min_interval_ms": 1000
    },
    "revision": 1,
    "run_at": "2026-11-07T00:00:00Z",
    "schedule_id": null,
    "status": "scheduled",
    "timezone": "Asia/Shanghai",
    "updated_at": "2026-11-07T00:00:00Z"
  },
  "request_id": "req_f24ec41a-2b20-4bfb-944d-b17788dd2821",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 5. 网络重试：同一 Idempotency-Key 重放，不会产生第二个任务

```http
POST /api/v1/tasks
Authorization: Bearer <access-token>
Idempotency-Key: task-2026-11-07-a
Content-Type: application/json

{
  "kind": "reservation",
  "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
  "run_at": "2026-11-07T00:00:00Z",
  "deadline_at": "2026-11-07T00:05:00Z",
  "timezone": "Asia/Shanghai",
  "arrangement": {
    "booking_date": "2026-11-07",
    "start_mode": "fixed",
    "start_time": "08:00",
    "duration_minutes": 180,
    "targets": [
      {
        "building_id": "2",
        "room_id": "29",
        "seat_names": [
          "64"
        ]
      }
    ],
    "fallback": {
      "allow_shorter": false,
      "min_duration_minutes": 60,
      "allow_later_start": false
    }
  },
  "retry_policy": {},
  "client_reference": "app-local-1"
}
```

```http
HTTP/1.1 201
Idempotency-Replayed: true

{
  "ok": true,
  "data": {
    "arrangement_snapshot": {
      "booking_date": "2026-11-07",
      "duration_minutes": 180,
      "fallback": {
        "allow_later_start": false,
        "allow_shorter": false,
        "min_duration_minutes": 60
      },
      "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
      "start_mode": "fixed",
      "start_time": "08:00",
      "targets": [
        {
          "building_id": "2",
          "room_id": "29",
          "seat_names": [
            "64"
          ]
        }
      ],
      "timezone": "Asia/Shanghai"
    },
    "attempt_count": 0,
    "booking_attempt_id": null,
    "cancel_requested": false,
    "client_reference": "app-local-1",
    "created_at": "2026-11-07T00:00:00Z",
    "deadline_at": "2026-11-07T00:05:00Z",
    "id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
    "kind": "reservation",
    "last_error": null,
    "login_attempts": 0,
    "next_attempt_at": "2026-11-07T00:00:00Z",
    "pause_requested": false,
    "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
    "reservation_id": null,
    "result_message": "",
    "retry_policy": {
      "max_booking_attempts": 3,
      "max_captcha_refreshes_per_attempt": 3,
      "max_login_attempts": 1,
      "min_interval_ms": 1000
    },
    "revision": 1,
    "run_at": "2026-11-07T00:00:00Z",
    "schedule_id": null,
    "status": "scheduled",
    "timezone": "Asia/Shanghai",
    "updated_at": "2026-11-07T00:00:00Z"
  },
  "request_id": "req_0023cff8-5af8-43de-9ab7-d06be2d50839",
  "server_time": "2026-11-07T00:00:00Z"
}

```

> 此时 App 可以退出。服务器 worker 在 `run_at` 后领取任务：登录检查 → 查询座位 → 自动识别预约验证码 → 写 ledger → 提交 → 在学校预约列表核验。

### 6. App 回到前台：查询任务结果

```http
GET /api/v1/tasks/tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8
Authorization: Bearer <access-token>
```

```http
HTTP/1.1 200

{
  "ok": true,
  "data": {
    "arrangement_snapshot": {
      "booking_date": "2026-11-07",
      "duration_minutes": 180,
      "fallback": {
        "allow_later_start": false,
        "allow_shorter": false,
        "min_duration_minutes": 60
      },
      "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
      "start_mode": "fixed",
      "start_time": "08:00",
      "targets": [
        {
          "building_id": "2",
          "room_id": "29",
          "seat_names": [
            "64"
          ]
        }
      ],
      "timezone": "Asia/Shanghai"
    },
    "attempt_count": 1,
    "booking_attempt_id": "bat_625ceaf3-6d55-4223-aa22-4beeffa95ce0",
    "cancel_requested": false,
    "client_reference": "app-local-1",
    "created_at": "2026-11-07T00:00:00Z",
    "deadline_at": "2026-11-07T00:05:00Z",
    "id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
    "kind": "reservation",
    "last_error": null,
    "login_attempts": 0,
    "next_attempt_at": null,
    "pause_requested": false,
    "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
    "reservation_id": "rsv_a9bfc38a-6c74-4f1e-9fba-3bef77de543d",
    "result_message": "",
    "retry_policy": {
      "max_booking_attempts": 3,
      "max_captcha_refreshes_per_attempt": 3,
      "max_login_attempts": 1,
      "min_interval_ms": 1000
    },
    "revision": 8,
    "run_at": "2026-11-07T00:00:00Z",
    "schedule_id": null,
    "status": "succeeded",
    "timezone": "Asia/Shanghai",
    "updated_at": "2026-11-07T00:00:00Z"
  },
  "request_id": "req_aba0b626-247b-4a2e-9f30-5d8d68e13d88",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 7. 查询学校核验后的预约

```http
GET /api/v1/reservations/rsv_a9bfc38a-6c74-4f1e-9fba-3bef77de543d
Authorization: Bearer <access-token>
```

```http
HTTP/1.1 200

{
  "ok": true,
  "data": {
    "allowed_actions": [
      "check-in",
      "cancel"
    ],
    "booking_date": "2026-11-07",
    "building_id": "2",
    "building_name": "崇山校区图书馆",
    "check_in_deadline": null,
    "created_at": "2026-11-07T00:00:00Z",
    "end_time": "11:00",
    "id": "rsv_a9bfc38a-6c74-4f1e-9fba-3bef77de543d",
    "location": "崇山校区图书馆3层三楼理科书库，座位号64",
    "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
    "return_deadline": null,
    "room_id": "29",
    "room_name": "三楼理科书库",
    "seat_id": "seat-64",
    "seat_name": "64",
    "start_time": "08:00",
    "status": "reserved",
    "sync_state": "synced",
    "synced_at": "2026-11-07T00:00:00Z",
    "timezone": "Asia/Shanghai",
    "upstream_reservation_id": "upstream-reader-1",
    "upstream_status": "RESERVE"
  },
  "request_id": "req_ad3cd726-4ae0-469d-ad75-fb56891dc6ec",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 8. 断线补偿：按游标读取持久化事件

```http
GET /api/v1/event-log?task_id=tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8&limit=5
Authorization: Bearer <access-token>
```

```http
HTTP/1.1 200

{
  "ok": true,
  "data": {
    "items": [
      {
        "event_id": "evt_08b3545f-4e6b-4ab0-8e3e-b3e236dbcae0",
        "type": "booking.succeeded",
        "occurred_at": "2026-11-07T00:00:00Z",
        "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
        "task_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
        "resource_id": "bat_625ceaf3-6d55-4223-aa22-4beeffa95ce0",
        "data": {
          "booking_attempt_id": "bat_625ceaf3-6d55-4223-aa22-4beeffa95ce0",
          "reservation_id": "rsv_a9bfc38a-6c74-4f1e-9fba-3bef77de543d"
        }
      },
      {
        "event_id": "evt_b6c4fc1d-67ec-42c7-af9f-abe9f5a117e6",
        "type": "task.succeeded",
        "occurred_at": "2026-11-07T00:00:00Z",
        "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
        "task_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
        "resource_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
        "data": {
          "cancel_requested": false,
          "reservation_id": "rsv_a9bfc38a-6c74-4f1e-9fba-3bef77de543d",
          "task_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8"
        }
      },
      {
        "event_id": "evt_201c129c-8750-4733-8dab-e0b1dce2cd35",
        "type": "booking.confirming",
        "occurred_at": "2026-11-07T00:00:00Z",
        "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
        "task_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
        "resource_id": "bat_625ceaf3-6d55-4223-aa22-4beeffa95ce0",
        "data": {
          "booking_attempt_id": "bat_625ceaf3-6d55-4223-aa22-4beeffa95ce0"
        }
      },
      {
        "event_id": "evt_8b9af864-4be6-4d04-b4aa-f59010f9cfc3",
        "type": "task.started",
        "occurred_at": "2026-11-07T00:00:00Z",
        "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
        "task_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
        "resource_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
        "data": {
          "task_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8"
        }
      },
      {
        "event_id": "evt_9629da36-4946-4377-90a2-07b30074d589",
        "type": "task.created",
        "occurred_at": "2026-11-07T00:00:00Z",
        "provider_account_id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
        "task_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
        "resource_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8",
        "data": {
          "run_at": "2026-11-07T00:00:00Z",
          "task_id": "tsk_63d4f0a9-c3a2-4db1-a640-486f5a9847f8"
        }
      }
    ],
    "next_cursor": null
  },
  "request_id": "req_c383c86b-961a-4b71-b974-9159100171cb",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 9. 为 SSE 换取一次性票据（无法设置 Authorization 的客户端）

```http
POST /api/v1/events/tickets
Authorization: Bearer <access-token>
```

```http
HTTP/1.1 201

{
  "ok": true,
  "data": {
    "expires_in": 60,
    "ticket": "<ticket>"
  },
  "request_id": "req_f0a16c96-d67d-4880-b5dd-142a19f4dc13",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 10. access 过期：一次性轮换 refresh

```http
POST /api/v1/auth/refresh
Content-Type: application/json

{
  "refresh_token": "<refresh-token>"
}
```

```http
HTTP/1.1 200

{
  "ok": true,
  "data": {
    "access_token": "<access-token>",
    "token_type": "Bearer",
    "expires_in": 900,
    "refresh_token": "<refresh-token>",
    "refresh_expires_in": 2592000,
    "user": {
      "id": "usr_1875928b-7f39-455d-bf73-1368d8e5e0d7",
      "display_name": "测试读者",
      "timezone": "Asia/Shanghai",
      "created_at": "2026-11-07T00:00:00Z",
      "revision": 1
    },
    "provider_account": {
      "id": "acc_6c2ea236-79e3-4e89-9f06-93f0a9aeee73",
      "provider_id": "lnu",
      "school_username_masked": "re**er",
      "session_status": "active",
      "credentials_stored": true,
      "auto_login_available": true,
      "session_checked_at": "2026-11-07T00:00:00Z",
      "revision": 1,
      "created_at": "2026-11-07T00:00:00Z",
      "deleted": false
    }
  },
  "request_id": "req_aac8f9dc-e174-41c6-8e89-12c18170d418",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 11. 退出当前设备（立即失效）

```http
POST /api/v1/auth/logout
Authorization: Bearer <access-token>
```

```http
HTTP/1.1 200

{
  "ok": true,
  "data": {
    "revoked": true
  },
  "request_id": "req_3f2c2059-ad0f-46a4-9256-033e46f1b46d",
  "server_time": "2026-11-07T00:00:00Z"
}

```

### 12. 退出后旧 access 不可用

```http
GET /api/v1/me
Authorization: Bearer <access-token>
```

```http
HTTP/1.1 401

{
  "ok": false,
  "error": {
    "code": "APP_SESSION_EXPIRED",
    "message": "App 会话无效或已过期",
    "retryable": false
  },
  "request_id": "req_dcd0a53d-d473-4fe0-8348-830fe8f62055",
  "server_time": "2026-11-07T00:00:00Z"
}

```
