CREATE INDEX rust_tasks_active_due ON tasks(COALESCE(next_at,run_at,created_at),id,lease_until)
 WHERE status IN ('scheduled','waiting_open','authenticating','planning','verifying','submitting','reconciling','retry_wait');
CREATE INDEX rust_attempts_active_due ON booking_attempts(COALESCE(next_at,run_at,created_at),id,lease_until)
 WHERE status IN ('queued','planning','verifying','submitting','reconciling') AND task_id IS NULL;
CREATE INDEX rust_operations_active_due ON reservation_operations(COALESCE(next_at,run_at,created_at),id,lease_until)
 WHERE status IN ('queued','running','reconciling');
CREATE INDEX rust_paused_deadlines ON tasks(deadline_at,lease_until,id) WHERE status='paused';
