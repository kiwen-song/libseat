#!/usr/bin/env python3
"""Verify real Android process recovery and navigation using a local mock only.

Requires a normal-entry debug APK built with ZUOYUE_SCHOOL=http://10.0.2.2:7793.
The tool clears this App's data on the specified emulator, uses a synthetic login,
and never connects to a real school. Flutter integration tests run separately.
"""

import argparse
from datetime import datetime
import json
from pathlib import Path
import re
import subprocess
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zipfile


ROOT = Path(__file__).resolve().parents[2]
PACKAGE = "com.zuoyue.app"
ACTIVITY = PACKAGE + "/com.zuoyue.zuoyue.MainActivity"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", default="emulator-5554")
    parser.add_argument("--apk", type=Path, default=ROOT / "app/build/app/outputs/flutter-apk/app-debug.apk")
    parser.add_argument("--mock", default="http://127.0.0.1:7793")
    parser.add_argument("--output", type=Path, default=ROOT / "docs/app/android-recovery-validation.json")
    args = parser.parse_args()
    assert args.device.startswith("emulator-"), "This tool clears emulator App data; physical devices are excluded"
    assert urllib.parse.urlsplit(args.mock).hostname in ("localhost", "127.0.0.1"), "Local mock only"
    with zipfile.ZipFile(args.apk) as apk:
        assert b"http://10.0.2.2:7793" in apk.read("assets/flutter_assets/kernel_blob.bin"), "Mock debug APK required"
    base = ["adb", "-s", args.device]
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    checks = []

    def adb(*parts):
        return subprocess.check_output(base + list(parts), text=True, timeout=20).strip()

    def control(path, body=None):
        request = urllib.request.Request(args.mock.rstrip("/") + path,
                                         data=json.dumps(body).encode() if body is not None else None,
                                         headers={"Content-Type": "application/json"})
        with opener.open(request, timeout=10) as response:
            return json.load(response)

    assert adb("shell", "getprop", "ro.kernel.qemu") == "1", "Emulator required"
    assert control("/").get("mock") == "LNU school + OCR (dev only)", "Not a mock school"

    def checked(label):
        checks.append(label)
        print("[PASS] " + label, flush=True)

    def ui():
        path = "/data/local/tmp/zuoyue-recovery-ui.xml"
        adb("shell", "uiautomator", "dump", path)
        xml = adb("shell", "cat", path)
        adb("shell", "rm", path)
        return ET.fromstring(xml)

    def labels(node):
        return [line.strip() for key in ("text", "content-desc")
                for line in node.get(key, "").splitlines()]

    def has(tree, label):
        return any(label in labels(node) for node in tree.iter("node") if node.get("package") == PACKAGE)

    def button(tree, label):
        parents = {child: node for node in tree.iter() for child in node}
        for node in tree.iter("node"):
            if node.get("package") != PACKAGE or label not in labels(node):
                continue
            target = node
            while target.get("clickable") != "true" and target in parents:
                target = parents[target]
            if target.get("clickable") == "true" and target.get("enabled") != "false":
                return target
        return None

    def wait(predicate, message, seconds=45):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            tree = ui()
            result = predicate(tree)
            if result is not None and result is not False:
                return result
            time.sleep(.2)
        raise AssertionError(message)

    def tap(node):
        values = [int(value) for value in re.findall(r"\d+", node.get("bounds", ""))]
        assert len(values) == 4
        adb("shell", "input", "tap", str((values[0] + values[2]) // 2), str((values[1] + values[3]) // 2))
        time.sleep(.3)

    def click(label):
        tap(wait(lambda tree: button(tree, label), "No enabled button: " + label))

    def fields(tree):
        return [node for node in tree.iter("node")
                if node.get("package") == PACKAGE and node.get("class") == "android.widget.EditText"
                and not any(child.get("class") == "android.widget.EditText" for child in list(node.iter("node"))[1:])]

    def enter(index, value):
        tap(wait(lambda tree: fields(tree) if len(fields(tree)) == 3 else False,
                 "Manual login fields unavailable")[index])
        adb("shell", "input", "text", value)

    def capture(name):
        image = subprocess.check_output(base + ["exec-out", "screencap", "-p"], timeout=15)
        (ROOT / "docs/app" / (name + ".png")).write_bytes(image)

    def launch():
        adb("shell", "am", "start", "-W", "-n", ACTIVITY, "--ez", "enable-impeller", "false")

    def cancel_calls(reservation_id):
        return sum(call["action"] == "cancel" and call["reservation_id"] == reservation_id
                   for call in control("/__mock/state")["action_calls"])

    username = "202699" + str(int(time.time()))
    control("/__mock/config", {"history_unavailable": False, "drop_next_action_response": False})
    try:
        adb("install", "-r", str(args.apk.resolve()))
        assert adb("shell", "pm", "clear", PACKAGE) == "Success"
        launch()
        tree = wait(lambda tree: tree if button(tree, "登录图书馆账号") is not None else False, "Manual home not visible")
        assert not has(tree, "服务") and not has(tree, "自动预约")
        checked("manual home has no prominent service selector")
        click("登录图书馆账号")
        enter(0, username)
        enter(1, "000000")
        enter(2, "abcd")
        adb("shell", "input", "keyevent", "4")
        click("登录")
        wait(lambda tree: not fields(tree) and button(tree, "找座") is not None, "Login did not finish")
        assert any(session["username"] == username for session in control("/__mock/state")["sessions"])
        checked("normal-entry Android App logs in directly to the mock school")

        click("房间偏好：三楼理科书库，另有 1 个备选")
        click("添加房间")
        click("二楼书库南")
        wait(lambda tree: has(tree, "房间顺序") and has(tree, "二楼书库南"), "Added room did not return to room order")
        click("添加房间")
        adb("shell", "input", "keyevent", "4")
        wait(lambda tree: has(tree, "房间顺序") and button(tree, "完成"), "Android back lost the room order draft")
        checked("Android system back restores the fallback room editor after adding a room")
        click("完成")
        wait(lambda tree: button(tree, "房间偏好：三楼理科书库，另有 2 个备选"), "Added fallback room was not committed")
        capture("android-fallback-added")
        checked("normal-entry Android taps add and commit a fallback room on home")

        school = control("/__mock/state")
        assert len(school["open_dates"]) >= 2
        reservation = control("/__mock/seed", {"username": username, "room": 29, "seat": "64",
                              "date": school["open_dates"][1], "begin": "08:00", "end": "10:00", "status": "RESERVE"})
        assert reservation["ok"]
        reservation_id = str(reservation["reservation"]["id"])
        click("刷新预约")
        wait(lambda tree: has(tree, "已预约"), "Reservation not visible")
        control("/__mock/config", {"history_unavailable": True, "drop_next_action_response": True})
        click("更多操作")
        click("取消预约")
        click("取消预约")
        wait(lambda tree: button(tree, "查询结果"), "Pending cancellation lacks a query button")
        assert cancel_calls(reservation_id) == 1
        capture("android-cancel-pending")
        checked("dropped cancellation response leaves a visible query action")

        old_pid = adb("shell", "pidof", PACKAGE)
        adb("shell", "am", "force-stop", PACKAGE)
        launch()
        wait(lambda tree: button(tree, "查询结果"), "Query action did not survive process restart")
        assert adb("shell", "pidof", PACKAGE) != old_pid
        assert cancel_calls(reservation_id) == 1
        capture("android-cancel-restart")
        checked("actual Android force-stop and cold restart recover the pending cancellation")

        click("查询结果")
        wait(lambda tree: button(tree, "查询结果"), "Pending action disappeared without school evidence")
        assert cancel_calls(reservation_id) == 1
        checked("manual query after restart remains pending during a history outage without repeating cancellation")
        control("/__mock/config", {"history_unavailable": False})
        wait(lambda tree: has(tree, "已取消") and not has(tree, "查询结果"), "Cancellation did not recover")
        assert cancel_calls(reservation_id) == 1
        capture("android-cancel-recovered")
        checked("query confirms alias-only school history without another cancellation request")
        click("再约一次")
        wait(lambda tree: button(tree, "找座"), "Booking remains blocked after cancellation recovery")
        checked("booking controls work after recovered cancellation")

        click("自己选座")
        tree = wait(lambda tree: tree if has(tree, "房间") and has(tree, "开始时间") and button(tree, "筛选座位") is not None else False,
                    "Manual seat filter page did not open")
        assert not has(tree, "自动预约服务")
        capture("android-seat-filters")
        adb("shell", "input", "keyevent", "4")
        wait(lambda tree: button(tree, "找座"), "Seat filters did not return to the manual homepage")
        checked("normal entry opens room and start-time filters and returns to manual booking")

        click("我的")
        tree = wait(lambda tree: tree if button(tree, "自动预约") is not None and has(tree, "实况通知") else False,
                    "My page is missing automatic reservations or live notifications")
        automatic = button(tree, "自动预约")
        live = next(node for node in tree.iter("node")
                    if node.get("package") == PACKAGE and "实况通知" in labels(node))
        assert int(re.findall(r"\d+", automatic.get("bounds", ""))[1]) < int(re.findall(r"\d+", live.get("bounds", ""))[1])
        checked("My page places automatic reservations above live notification settings")
        capture("android-new-me")
        click("账号")
        wait(lambda tree: button(tree, "返回我的"), "Account toolbar back missing")
        adb("shell", "input", "keyevent", "4")
        wait(lambda tree: button(tree, "账号") is not None and not has(tree, "返回我的"), "Android back did not return to My page")
        click("账号")
        click("返回我的")
        wait(lambda tree: button(tree, "账号") is not None and not has(tree, "返回我的"), "Toolbar back did not return to My page")
        checked("Android system back and Material toolbar arrow agree on parent navigation")
        click("自动预约")
        wait(lambda tree: has(tree, "重复") and has(tree, "结束时间"), "Automatic scheduling page did not open")
        capture("android-automatic-settings")
        adb("shell", "input", "keyevent", "4")
        tree = wait(lambda tree: tree if button(tree, "自动预约") is not None and not has(tree, "结束时间") else False, "Android back did not return to My page")
        assert not has(tree, "自动预约服务")
        click("账号")
        tree = wait(lambda tree: tree if has(tree, "记住密码") else False, "Manual account profile was not restored")
        assert not has(tree, "保存密码") and not has(tree, "服务器")
        click("返回我的")
        checked("Android system back restores the manual account profile after automatic reservations")
        click("自动预约")
        click("返回我的")
        tree = wait(lambda tree: tree if button(tree, "自动预约") is not None and not has(tree, "结束时间") else False, "Toolbar did not restore My page")
        assert not has(tree, "自动预约服务")
        click("预约")
        tree = wait(lambda tree: tree if button(tree, "找座") is not None else False, "Manual home did not return")
        assert not has(tree, "登录图书馆账号")
        capture("android-new-home")
        checked("My automatic reservation submenu preserves the manual login when returning")

        pid = adb("shell", "pidof", PACKAGE)
        log = adb("logcat", "-d", "--pid=" + pid)
        errors = [line for line in log.splitlines() if re.search(r"FATAL EXCEPTION|Unhandled Exception|Fatal signal|E/flutter", line)]
        assert not errors, errors
        checked("normal-entry recovery flow has no App runtime exception markers")
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps({"date": datetime.now().date().isoformat(), "school": "local mock only",
                              "renderer": "Skia", "normal_entrypoint": "lib/main.dart", "android_process_restart_tested": True,
                              "checks": checks, "checks_count": len(checks), "cancellation_requests_for_restarted_operation": 1,
                              "real_school_requests": False, "real_cancellations": 0}, ensure_ascii=False, indent=2) + "\n")
        print(f"{len(checks)}/{len(checks)} Android recovery checks passed", flush=True)
    finally:
        control("/__mock/config", {"history_unavailable": False, "drop_next_action_response": False})


if __name__ == "__main__":
    main()
