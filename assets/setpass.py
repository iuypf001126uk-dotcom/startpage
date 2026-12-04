#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""NetVerify 控制台管理员改密小工具（一次性 sidecar）。

用途：临时运行在 NetVerify 服务器上，用户打开 /<TOKEN> 页面，
输入两遍新密码后，把 config.json 里的 admin_pass_hash 换成新密码的哈希
（算法与 server.py 的 hash_password_legacy 完全一致：
sha256((salt + ":" + password).encode("utf-8")).hexdigest()），
重启 netverify 服务并实际登录验证一次。成功后写标记文件并自动退出。
进程启动 30 分钟未完成自动退出；只允许成功一次；密码不写入任何日志/文件。
"""
import hashlib
import hmac
import json
import os
import shutil
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = "d34023d28194956a68ddf8499352ad46"
PORT = int(os.environ.get("NV_SETPASS_PORT", "8781"))
CONFIG_PATH = os.environ.get("NV_SETPASS_CONFIG", "/opt/netverify/server/config.json")
BACKUP_PATH = CONFIG_PATH + ".bak-setpass"
MARKER_PATH = os.environ.get("NV_SETPASS_MARKER", "/tmp/setpass-done")
BASE_URL = os.environ.get("NV_SETPASS_BASE", "http://127.0.0.1:8780")
SERVICE_NAME = os.environ.get("NV_SETPASS_SERVICE", "netverify")
USE_SYSTEMD = os.environ.get("NV_SETPASS_NO_SYSTEMD", "") != "1"
LIFETIME_SECONDS = 30 * 60

START_TS = time.time()
DONE = threading.Event()


def hash_password_legacy(password, salt):
    """与 server.py 完全一致：一期格式 sha256(salt:password)。"""
    return hashlib.sha256((salt + ":" + password).encode("utf-8")).hexdigest()


def http_get(url, timeout=10):
    with urllib.request.urlopen(url, timeout=timeout) as resp:
        return resp.status, resp.read().decode("utf-8", "replace")


def restart_service():
    if not USE_SYSTEMD:
        return True, ""
    try:
        r = subprocess.run(["systemctl", "restart", SERVICE_NAME],
                           capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            return False, "systemctl restart 失败: " + (r.stderr or r.stdout or "")[:200]
        return True, ""
    except Exception as e:
        return False, "systemctl restart 异常: " + str(e)


def change_password(new_pw):
    """改密全流程。返回 (ok, message)。失败时回滚配置。"""
    try:
        with open(CONFIG_PATH, "r", encoding="utf-8") as f:
            cfg = json.load(f)
    except Exception as e:
        return False, "读取 config.json 失败: " + str(e)
    salt = cfg.get("admin_pass_salt")
    admin_user = cfg.get("admin_user", "admin")
    if not salt:
        return False, "config.json 里没有 admin_pass_salt，未做任何修改"

    # 先备份，再写新哈希（其余配置不动）
    try:
        shutil.copyfile(CONFIG_PATH, BACKUP_PATH)
        cfg["admin_pass_hash"] = hash_password_legacy(new_pw, salt)
        tmp_path = CONFIG_PATH + ".tmp-setpass"
        with open(tmp_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f, ensure_ascii=False, indent=2)
        os.replace(tmp_path, CONFIG_PATH)
    except Exception as e:
        return False, "写入 config.json 失败: " + str(e)

    def rollback():
        try:
            shutil.copyfile(BACKUP_PATH, CONFIG_PATH)
            restart_service()
        except Exception:
            pass

    ok, msg = restart_service()
    if not ok:
        rollback()
        return False, msg + "（已回滚配置）"

    time.sleep(2)
    # 健康检查
    try:
        status, body = http_get(BASE_URL + "/api/health", timeout=10)
        if status != 200 or '"ok": true' not in body:
            rollback()
            return False, "服务重启后健康检查未通过（已回滚配置）"
    except Exception as e:
        rollback()
        return False, "服务重启后健康检查异常: " + str(e) + "（已回滚配置）"

    # 用新密码实际登录一次验证
    try:
        data = urllib.parse.urlencode(
            {"username": admin_user, "password": new_pw}).encode("utf-8")
        req = urllib.request.Request(BASE_URL + "/admin/login", data=data,
                                     method="POST")
        with urllib.request.urlopen(req, timeout=10) as resp:
            body = resp.read().decode("utf-8", "replace")
            cookie = resp.headers.get("Set-Cookie", "") or ""
        if "账号或口令错误" in body or ("登录成功" not in body and "nv_session" not in cookie):
            rollback()
            return False, "新密码登录验证未通过（已回滚配置）"
    except Exception as e:
        rollback()
        return False, "新密码登录验证异常: " + str(e) + "（已回滚配置）"

    # 全部成功：写标记（只含时间，不含密码）
    try:
        with open(MARKER_PATH, "w", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S %z") + "\n")
    except Exception:
        pass
    return True, "密码已修改成功，可以关掉这个页面了"


PAGE = """<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>NetVerify 改密</title></head>
<body style="font-family:sans-serif;margin:60px auto;max-width:340px;padding:0 16px">
<h3>NetVerify 控制台改密页</h3>
<p style="color:#555">这是 NetVerify 控制台的管理员改密页面。输入两遍新密码（至少 8 位），提交后立即生效。</p>
{msg}
<form method="post" action="/{token}">
<p>新密码<br><input type="password" name="pw1" style="width:100%;padding:8px" autocomplete="new-password"></p>
<p>确认密码<br><input type="password" name="pw2" style="width:100%;padding:8px" autocomplete="new-password"></p>
<p><button type="submit" style="padding:8px 20px">提交修改</button></p>
</form>
</body></html>"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # 不记录请求细节，避免任何敏感信息落日志
        pass

    def _path_ok(self):
        path = urllib.parse.urlparse(self.path).path
        return hmac.compare_digest(path, "/" + TOKEN)

    def _send_html(self, html, status=200):
        data = html.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _page(self, msg=""):
        m = ('<p style="color:#c00">' + msg + "</p>") if msg else ""
        return PAGE.replace("{msg}", m).replace("{token}", TOKEN)

    def do_GET(self):
        if not self._path_ok():
            self._send_html("not found", 404)
            return
        self._send_html(self._page())

    def do_POST(self):
        if not self._path_ok():
            self._send_html("not found", 404)
            return
        if DONE.is_set():
            self._send_html(self._page("已经修改过了，这个页面已失效。"))
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length).decode("utf-8", "replace")
            params = urllib.parse.parse_qs(raw)
            pw1 = (params.get("pw1") or [""])[0]
            pw2 = (params.get("pw2") or [""])[0]
        except Exception:
            pw1 = pw2 = ""
        if pw1 != pw2:
            self._send_html(self._page("两次输入的密码不一致，请重新输入。"))
            return
        if len(pw1) < 8:
            self._send_html(self._page("密码长度至少 8 位，请重新输入。"))
            return
        ok, msg = change_password(pw1)
        if not ok:
            self._send_html(self._page("修改失败：" + msg))
            return
        DONE.set()
        self._send_html(self._page(msg))
        # 成功后进程自行退出（端口释放）
        threading.Thread(target=_shutdown_soon, daemon=True).start()

    def do_HEAD(self):
        self._send_html("not found", 404)


def _shutdown_soon():
    time.sleep(1.0)
    try:
        SERVER.shutdown()
    except Exception:
        pass
    os._exit(0)


def _lifetime_guard():
    while time.time() - START_TS < LIFETIME_SECONDS:
        if DONE.is_set():
            return
        time.sleep(2)
    if not DONE.is_set():
        os._exit(0)


SERVER = None


def main():
    global SERVER
    SERVER = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    threading.Thread(target=_lifetime_guard, daemon=True).start()
    try:
        SERVER.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
