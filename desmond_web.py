#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Desmond MD 批量流水线 Web 图形界面（标准库 http.server，无需 tkinter/Tcl/Tk）。

在 CentOS 7 登录节点上运行，用户在浏览器访问 http://<登录节点>:<端口>
即可使用。所有实际工作由 bin/desmond-* 脚本完成，界面只负责拼装命令行、
在后台线程执行、并通过 SSE 实时推送日志。

依赖：Python 3 标准库（http.server, socketserver, subprocess, threading 等）。
无需任何第三方包，也无需 Tcl/Tk。

用法：
    python3 desmond_web.py --root /opt/desmond_md_pipeline --port 8080
然后在 VNC 浏览器打开 http://<登录节点主机名>:8080
"""

import os
import sys
import json
import signal
import subprocess
import threading
import queue
import uuid
import argparse
from urllib.parse import urlparse, parse_qs
import socketserver
from http.server import BaseHTTPRequestHandler, HTTPServer


PIPELINE_ROOT = os.path.abspath(os.path.dirname(os.path.abspath(__file__)))
BIN_DIR = os.path.join(PIPELINE_ROOT, "bin")

# 进程注册表：pid -> {proc, log_q, thread, finished, exit_code}
PROCESSES = {}
PROCESSES_LOCK = threading.Lock()

SSE_HEARTBEAT = 5  # 秒


# ---------------------------------------------------------------------------
# 命令元数据与表单定义
# ---------------------------------------------------------------------------
# 字段类型：text, bool, select, textarea
COMMAND_SPECS = {
    "check": {
        "label": "环境检查",
        "desc": "desmond-check：登录节点环境自检（无参数）",
        "fields": [],
    },
    "smoke": {
        "label": "GPU 冒烟",
        "desc": "desmond-smoke：GPU/license/环境冒烟测试（无参数）",
        "fields": [],
    },
    "root": {
        "label": "当前根目录",
        "desc": "desmond-root：打印实际生效的工作区根目录（无参数）",
        "fields": [],
    },
    "init": {
        "label": "初始化工作区",
        "desc": "desmond-init：创建工作区并批量生成体系配置",
        "fields": [
            {"name": "work_root", "type": "text", "label": "工作区 --work-root", "default": "", "help": "留空则用当前目录（集群上的绝对路径）"},
            {"name": "force", "type": "bool", "label": "允许不安全位置 --force", "default": False},
            {"name": "no_bashrc", "type": "bool", "label": "不改 ~/.bashrc --no-bashrc", "default": False},
            {"name": "no_systems", "type": "bool", "label": "不生成体系 --no-systems", "default": False, "help": "仅创建工作区布局"},
            {"name": "input_dir", "type": "text", "label": "输入目录 --input-dir", "default": "", "help": "扫描该目录下的 *.pdb/*.mae/*.maegz"},
            {"name": "manifest", "type": "text", "label": "清单文件 --manifest", "default": "", "help": "显式列出结构文件（与输入目录互斥）"},
            {"name": "recursive", "type": "bool", "label": "递归扫描 --recursive", "default": False},
            {"name": "ligand_chain", "type": "text", "label": "配体链 --ligand-chain", "default": "", "help": "留空自动检测"},
            {"name": "ligand_resname", "type": "text", "label": "配体残基名 --ligand-resname", "default": "", "help": "逗号分隔"},
            {"name": "ligand_asl", "type": "text", "label": "配体 ASL --ligand-asl", "default": "", "help": "复杂情况用 ASL"},
            {"name": "ligand_regex", "type": "text", "label": "文件名正则 --ligand-regex", "default": "", "help": "从文件名提取配体名"},
            {"name": "structure_field", "type": "select", "label": "结构字段 --structure-field", "default": "input", "options": ["input", "prepared"], "help": "prepared 仅支持 MAE/maegz"},
            {"name": "name_template", "type": "text", "label": "命名模板 --name-template", "default": "{stem}", "help": "字段: {stem} {target} {ligand} {index}"},
            {"name": "target", "type": "text", "label": "target --target", "default": "", "help": "供 {target} 用"},
            {"name": "ligand_name_source", "type": "text", "label": "配体名来源 --ligand-name-source", "default": "filename,resname,index", "help": "优先级列表"},
            {"name": "name_conflict", "type": "select", "label": "命名冲突 --name-conflict", "default": "error", "options": ["error", "suffix"]},
            {"name": "on_existing", "type": "select", "label": "已存在时 --on-existing", "default": "skip", "options": ["skip", "overwrite", "error"]},
            {"name": "dry_run", "type": "bool", "label": "仅预览 --dry-run", "default": False, "help": "不写入任何配置"},
        ],
    },
    "systems": {
        "label": "生成体系",
        "desc": "desmond-systems：扫描结构批量生成 systems/*.conf，不提交",
        "fields": [
            {"name": "input_dir", "type": "text", "label": "输入目录 --input-dir", "default": "", "help": "扫描该目录下的 *.pdb/*.mae/*.maegz"},
            {"name": "manifest", "type": "text", "label": "清单文件 --manifest", "default": "", "help": "显式列出结构文件（与输入目录互斥）"},
            {"name": "recursive", "type": "bool", "label": "递归扫描 --recursive", "default": False},
            {"name": "ligand_chain", "type": "text", "label": "配体链 --ligand-chain", "default": "", "help": "留空自动检测"},
            {"name": "ligand_resname", "type": "text", "label": "配体残基名 --ligand-resname", "default": "", "help": "逗号分隔"},
            {"name": "ligand_asl", "type": "text", "label": "配体 ASL --ligand-asl", "default": "", "help": "复杂情况用 ASL"},
            {"name": "ligand_regex", "type": "text", "label": "文件名正则 --ligand-regex", "default": "", "help": "从文件名提取配体名"},
            {"name": "structure_field", "type": "select", "label": "结构字段 --structure-field", "default": "input", "options": ["input", "prepared"], "help": "prepared 仅支持 MAE/maegz"},
            {"name": "name_template", "type": "text", "label": "命名模板 --name-template", "default": "{stem}", "help": "字段: {stem} {target} {ligand} {index}"},
            {"name": "target", "type": "text", "label": "target --target", "default": "", "help": "供 {target} 用"},
            {"name": "ligand_name_source", "type": "text", "label": "配体名来源 --ligand-name-source", "default": "filename,resname,index", "help": "优先级列表"},
            {"name": "name_conflict", "type": "select", "label": "命名冲突 --name-conflict", "default": "error", "options": ["error", "suffix"]},
            {"name": "on_existing", "type": "select", "label": "已存在时 --on-existing", "default": "skip", "options": ["skip", "overwrite", "error"]},
            {"name": "dry_run", "type": "bool", "label": "仅预览 --dry-run", "default": False, "help": "不写入任何配置"},
        ],
    },
    "submit": {
        "label": "单体系提交",
        "desc": "desmond-submit：提交一个体系的 PBS 依赖链",
        "fields": [
            {"name": "conf", "type": "text", "label": "体系配置 <system.conf>", "default": "", "help": "必填，systems/<name>.conf（集群上的绝对路径）", "positional": True},
            {"name": "dry_run", "type": "bool", "label": "仅预览 --dry-run", "default": False, "help": "渲染 PBS 但不提交"},
            {"name": "from_stage", "type": "select", "label": "起始阶段 --from", "default": "", "options": ["", "prep", "min", "md", "analysis", "mmgbsa"], "help": "留空=prep"},
            {"name": "force", "type": "select", "label": "强制重跑 --force", "default": "", "options": ["", "all", "prepwizard", "setup", "min", "md", "analysis", "mmgbsa"], "help": "留空=不强制，all=全部重跑"},
            {"name": "restart_md", "type": "bool", "label": "续跑 MD --restart-md", "default": False, "help": "实验性，2021-2 不可靠"},
            {"name": "no_analysis", "type": "bool", "label": "不做分析 --no-analysis", "default": False},
            {"name": "no_mmgbsa", "type": "bool", "label": "不做 MM-GBSA --no-mmgbsa", "default": False},
        ],
    },
    "batch": {
        "label": "批量提交",
        "desc": "desmond-batch：批量提交多个体系",
        "fields": [
            {"name": "paths", "type": "textarea", "label": "体系路径（目录或 .conf，每行一个）", "default": "", "help": "可填多个目录/.conf，每行一个（集群上的绝对路径）", "positional": True},
            {"name": "dry_run", "type": "bool", "label": "仅预览 --dry-run", "default": False},
            {"name": "from_stage", "type": "select", "label": "起始阶段 --from", "default": "", "options": ["", "prep", "min", "md", "analysis", "mmgbsa"], "help": "留空=prep"},
            {"name": "force_stage", "type": "select", "label": "强制重跑 --force-stage", "default": "", "options": ["", "all", "prepwizard", "setup", "min", "md", "analysis", "mmgbsa"], "help": "留空=不强制，all=全部"},
            {"name": "restart_md", "type": "bool", "label": "续跑 MD --restart-md", "default": False},
            {"name": "no_analysis", "type": "bool", "label": "不做分析 --no-analysis", "default": False},
            {"name": "no_mmgbsa", "type": "bool", "label": "不做 MM-GBSA --no-mmgbsa", "default": False},
        ],
    },
    "status": {
        "label": "状态查看",
        "desc": "desmond-status：查看当前阶段/ETA/告警",
        "fields": [
            {"name": "all", "type": "bool", "label": "显示全部 --all", "default": False, "help": "列出所有项目"},
            {"name": "project", "type": "text", "label": "项目 SYSTEM_NAME / 目录（可选）", "default": "", "help": "留空=当前目录相关", "positional": True},
        ],
    },
    "results": {
        "label": "收集结果",
        "desc": "desmond-results：汇总 RMSD 图与 MM-GBSA 表",
        "fields": [
            {"name": "project", "type": "text", "label": "项目 SYSTEM_NAME / 目录（可选）", "default": "", "help": "留空=汇总全部", "positional": True},
        ],
    },
}


# ---------------------------------------------------------------------------
# 工具函数
# ---------------------------------------------------------------------------
def flag_for(name):
    """字段名转 CLI flag：work_root -> --work-root"""
    return "--" + name.replace("_", "-")


def build_cmd(cmd_key, args):
    """拼装完整命令列表"""
    script = os.path.join(BIN_DIR, "desmond-" + cmd_key)
    if not os.path.exists(script):
        return None, "未找到脚本: %s" % script
    if os.access(script, os.X_OK):
        return [script] + list(args), None
    return ["bash", script] + list(args), None


class ProcessInfo:
    def __init__(self, pid, proc, log_q, thread):
        self.pid = pid
        self.proc = proc
        self.log_q = log_q
        self.thread = thread
        self.finished = False
        self.exit_code = None


def start_process(cmd_key, args, cwd=None):
    full_cmd, err = build_cmd(cmd_key, args)
    if err:
        return None, err

    env = os.environ.copy()
    if cwd and not os.path.isdir(cwd):
        cwd = None

    try:
        proc = subprocess.Popen(
            full_cmd, cwd=cwd, env=env,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            universal_newlines=True, bufsize=1,
            start_new_session=True,
        )
    except Exception as exc:
        return None, "启动失败：%s" % exc

    pid = str(uuid.uuid4())
    log_q = queue.Queue()

    def reader():
        try:
            for line in iter(proc.stdout.readline, ""):
                log_q.put(("line", line.rstrip("\n")))
        except Exception as exc:
            log_q.put(("line", "读取输出出错：%s" % exc))
        finally:
            try:
                proc.stdout.close()
            except Exception:
                pass
            proc.wait()
            log_q.put(("exit", proc.returncode))

    thread = threading.Thread(target=reader, daemon=True)
    thread.start()

    with PROCESSES_LOCK:
        PROCESSES[pid] = ProcessInfo(pid, proc, log_q, thread)

    return pid, None


def stop_process(pid):
    with PROCESSES_LOCK:
        info = PROCESSES.get(pid)
    if not info or info.finished:
        return False
    proc = info.proc
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
    except Exception:
        try:
            proc.terminate()
        except Exception:
            pass
    # 3 秒后若仍存活则强杀
    def force_kill():
        try:
            if proc.poll() is None:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
    threading.Timer(3.0, force_kill).start()
    return True


# ---------------------------------------------------------------------------
# HTTP 服务器
# ---------------------------------------------------------------------------
class ThreadingHTTPServer(socketserver.ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class Handler(BaseHTTPRequestHandler):
    server_version = "DesmondWeb/1.0"

    def log_message(self, format, *args):
        # 关闭默认访问日志，保持 stderr 干净
        pass

    def send_json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def read_body(self):
        length = int(self.headers.get("Content-Length", 0))
        if length <= 0:
            return b""
        return self.rfile.read(length)

    # -- GET ---------------------------------------------------------------
    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path
        query = parse_qs(parsed.query)

        if path == "/":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            html = HTML_PAGE.encode("utf-8")
            self.send_header("Content-Length", str(len(html)))
            self.end_headers()
            self.wfile.write(html)
            return

        if path == "/api/commands":
            # 只返回元数据，不包含敏感路径
            meta = {}
            for key, spec in COMMAND_SPECS.items():
                meta[key] = {
                    "label": spec["label"],
                    "desc": spec["desc"],
                    "fields": spec["fields"],
                }
            self.send_json(200, meta)
            return

        if path == "/api/log":
            pid = query.get("pid", [None])[0]
            if not pid:
                self.send_json(400, {"error": "missing pid"})
                return
            with PROCESSES_LOCK:
                info = PROCESSES.get(pid)
            if not info:
                self.send_json(404, {"error": "process not found"})
                return

            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "keep-alive")
            self.end_headers()

            try:
                while not info.finished:
                    try:
                        kind, val = info.log_q.get(timeout=1.0)
                        self.wfile.write(("data: %s\n\n" % json.dumps([kind, val], ensure_ascii=False)).encode("utf-8"))
                        self.wfile.flush()
                        if kind == "exit":
                            info.finished = True
                            info.exit_code = val
                            break
                    except queue.Empty:
                        self.wfile.write(b": heartbeat\n\n")
                        self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            return

        if path.startswith("/api/status/"):
            pid = path.rsplit("/", 1)[1]
            with PROCESSES_LOCK:
                info = PROCESSES.get(pid)
            if not info:
                self.send_json(404, {"error": "process not found"})
                return
            self.send_json(200, {"finished": info.finished, "exit_code": info.exit_code})
            return

        self.send_json(404, {"error": "not found"})

    # -- POST --------------------------------------------------------------
    def do_POST(self):
        parsed = urlparse(self.path)
        path = parsed.path

        if path == "/api/run":
            try:
                data = json.loads(self.read_body() or b"{}")
            except Exception:
                self.send_json(400, {"error": "invalid json"})
                return
            cmd_key = data.get("cmd")
            args = data.get("args", [])
            cwd = data.get("cwd") or None
            if not cmd_key:
                self.send_json(400, {"error": "missing cmd"})
                return
            pid, err = start_process(cmd_key, args, cwd)
            if err:
                self.send_json(400, {"error": err})
                return
            self.send_json(200, {"pid": pid})
            return

        if path.startswith("/api/stop/"):
            pid = path.rsplit("/", 1)[1]
            ok = stop_process(pid)
            self.send_json(200, {"ok": ok})
            return

        self.send_json(404, {"error": "not found"})


# ---------------------------------------------------------------------------
# HTML 页面（单文件，内嵌 CSS/JS）
# ---------------------------------------------------------------------------
HTML_PAGE = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<title>Desmond MD 批量流水线 · Web 图形界面</title>
<style>
* { box-sizing: border-box; }
body { font-family: Arial, Helvetica, sans-serif; margin: 0; background: #f4f6f8; color: #222; }
.app { display: flex; height: 100vh; overflow: hidden; }
.nav { width: 210px; background: #2c3e50; color: #ecf0f1; display: flex; flex-direction: column; overflow-y: auto; }
.nav .title { padding: 14px 12px; font-size: 15px; font-weight: bold; border-bottom: 1px solid #34495e; }
.nav .subtitle { font-size: 12px; opacity: 0.75; padding: 0 12px 10px; }
.nav button { width: 100%; text-align: left; padding: 10px 12px; border: none; background: transparent; color: #bdc3c7; font-size: 13px; cursor: pointer; border-bottom: 1px solid #34495e; }
.nav button:hover { background: #34495e; color: #fff; }
.nav button.active { background: #3498db; color: #fff; font-weight: bold; }
.main { flex: 1; overflow: hidden; display: flex; flex-direction: column; }
.header { padding: 12px 18px; background: #fff; border-bottom: 1px solid #e1e4e8; display: flex; justify-content: space-between; align-items: center; }
.header h1 { margin: 0; font-size: 18px; font-weight: bold; color: #2c3e50; }
.header .sub { font-size: 12px; color: #7f8c8d; margin-top: 2px; }
.toolbar { padding: 8px 18px; background: #fff; border-bottom: 1px solid #e1e4e8; display: flex; gap: 8px; align-items: center; }
.btn-run { background: #2ecc71; color: #fff; border: none; padding: 8px 16px; font-size: 14px; font-weight: bold; border-radius: 4px; cursor: pointer; }
.btn-run:disabled { background: #95a5a6; cursor: not-allowed; }
.btn-stop { background: #e74c3c; color: #fff; border: none; padding: 8px 16px; font-size: 14px; font-weight: bold; border-radius: 4px; cursor: pointer; }
.btn-stop:disabled { background: #95a5a6; cursor: not-allowed; }
.btn-secondary { background: #ecf0f1; color: #2c3e50; border: 1px solid #bdc3c7; padding: 6px 12px; font-size: 13px; border-radius: 4px; cursor: pointer; }
.btn-secondary:hover { background: #d5dbdb; }
.content { flex: 1; overflow-y: auto; padding: 18px; background: #fafbfc; }
.card { background: #fff; border: 1px solid #e1e4e8; border-radius: 6px; padding: 16px; margin-bottom: 14px; }
.card-title { font-size: 16px; font-weight: bold; color: #2c3e50; margin: 0 0 8px 0; }
.card-desc { font-size: 13px; color: #7f8c8d; margin: 0 0 14px 0; }
.form-row { display: flex; gap: 10px; margin-bottom: 10px; align-items: center; flex-wrap: wrap; }
.form-row label { min-width: 150px; font-size: 13px; color: #34495e; }
.form-row input[type="text"], .form-row select, .form-row textarea { flex: 1; min-width: 200px; padding: 6px 8px; font-size: 13px; border: 1px solid #bdc3c7; border-radius: 4px; background: #fff; }
.form-row input[type="checkbox"] { margin: 0; }
.form-help { font-size: 11px; color: #95a5a6; margin-left: 6px; }
.log-card { background: #fff; border: 1px solid #e1e4e8; border-radius: 6px; padding: 0; margin-top: 10px; }
.log-header { padding: 8px 14px; border-bottom: 1px solid #e1e4e8; font-size: 13px; font-weight: bold; color: #2c3e50; display: flex; justify-content: space-between; align-items: center; }
.log-status { font-weight: normal; font-size: 12px; color: #7f8c8d; }
#log { font-family: Consolas, Monaco, monospace; font-size: 12px; padding: 12px 14px; background: #1e1e1e; color: #d4d4d4; height: 320px; overflow-y: auto; white-space: pre-wrap; word-break: break-all; margin: 0; }
.log-cmd { color: #61afef; }
.log-ok { color: #98c379; }
.log-warn { color: #d19a66; }
.log-fail { color: #e06c75; }
.log-meta { color: #5c6370; }
.log-default { color: #d4d4d4; }
.help-modal { position: fixed; top: 0; left: 0; width: 100%; height: 100%; background: rgba(0,0,0,0.5); display: none; justify-content: center; align-items: center; z-index: 1000; }
.help-box { background: #fff; border-radius: 6px; padding: 20px; max-width: 700px; max-height: 80vh; overflow-y: auto; box-shadow: 0 4px 12px rgba(0,0,0,0.3); }
.help-box h2 { margin-top: 0; font-size: 18px; color: #2c3e50; }
.help-box pre { background: #f8f9fa; border: 1px solid #e1e4e8; padding: 10px; border-radius: 4px; font-size: 12px; overflow-x: auto; }
.close-help { background: #2ecc71; color: #fff; border: none; padding: 6px 14px; border-radius: 4px; cursor: pointer; float: right; }
</style>
</head>
<body>
<div class="app">
  <div class="nav">
    <div class="title">Desmond MD</div>
    <div class="subtitle">批量流水线 Web 界面</div>
    <div id="nav-list"></div>
  </div>
  <div class="main">
    <div class="header">
      <div>
        <h1 id="cmd-title">选择一个操作</h1>
        <div class="sub" id="cmd-desc"></div>
      </div>
      <div class="help-modal" id="help-modal">
        <div class="help-box">
          <h2>帮助</h2>
          <div id="help-content"></div>
          <button class="close-help" onclick="document.getElementById('help-modal').style.display='none'">关闭</button>
        </div>
      </div>
    </div>
    <div class="toolbar">
      <button class="btn-run" id="btn-run" onclick="onRun()">▶ 运行</button>
      <button class="btn-stop" id="btn-stop" onclick="onStop()" disabled>■ 停止</button>
      <button class="btn-secondary" onclick="clearLog()">清空日志</button>
      <button class="btn-secondary" onclick="saveLog()">保存日志</button>
      <button class="btn-secondary" onclick="showHelp()">帮助</button>
    </div>
    <div class="content">
      <div id="form-area"></div>
      <div class="log-card">
        <div class="log-header">
          <span>运行日志</span>
          <span class="log-status" id="log-status">空闲</span>
        </div>
        <pre id="log"></pre>
      </div>
    </div>
  </div>
</div>

<script>
const COMMANDS = {};
let currentKey = null;
let currentPid = null;
let evtSource = null;
let running = false;

async function loadCommands() {
  const res = await fetch('/api/commands');
  const data = await res.json();
  Object.assign(COMMANDS, data);
  renderNav();
  if (Object.keys(COMMANDS).length > 0) {
    selectCommand(Object.keys(COMMANDS)[0]);
  }
}

function renderNav() {
  const list = document.getElementById('nav-list');
  list.innerHTML = '';
  for (const key in COMMANDS) {
    const spec = COMMANDS[key];
    const btn = document.createElement('button');
    btn.textContent = spec.label;
    if (key === currentKey) btn.className = 'active';
    btn.onclick = () => selectCommand(key);
    list.appendChild(btn);
  }
}

function selectCommand(key) {
  currentKey = key;
  const spec = COMMANDS[key];
  document.getElementById('cmd-title').textContent = spec.label;
  document.getElementById('cmd-desc').textContent = spec.desc;
  renderNav();
  renderForm(spec);
  clearLog();
  setRunning(false);
}

function renderForm(spec) {
  const area = document.getElementById('form-area');
  area.innerHTML = '';
  if (!spec.fields || spec.fields.length === 0) {
    area.innerHTML = '<div class="card"><div class="card-title">' + spec.label + '</div><div class="card-desc">' + spec.desc + '</div><p style="color:#7f8c8d;font-size:13px">该命令无需额外参数，直接点击“运行”。</p></div>';
    return;
  }
  let html = '<div class="card"><div class="card-title">' + spec.label + '</div><div class="card-desc">' + spec.desc + '</div>';
  for (const f of spec.fields) {
    html += '<div class="form-row">';
    html += '<label>' + f.label + '</label>';
    if (f.type === 'bool') {
      html += '<input type="checkbox" id="field_' + f.name + '" ' + (f.default ? 'checked' : '') + '>';
    } else if (f.type === 'textarea') {
      html += '<textarea id="field_' + f.name + '" rows="3" placeholder="' + (f.help || '') + '">' + f.default + '</textarea>';
    } else if (f.type === 'select') {
      html += '<select id="field_' + f.name + '">';
      for (const opt of f.options) {
        const sel = (opt === f.default) ? 'selected' : '';
        html += '<option value="' + escapeHtml(opt) + '" ' + sel + '>' + escapeHtml(opt) + '</option>';
      }
      html += '</select>';
    } else {
      html += '<input type="text" id="field_' + f.name + '" value="' + escapeHtml(f.default) + '" placeholder="' + escapeHtml(f.help || '') + '">';
    }
    if (f.help) html += '<span class="form-help">' + escapeHtml(f.help) + '</span>';
    html += '</div>';
  }
  html += '</div>';
  area.innerHTML = html;
}

function escapeHtml(s) {
  return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

function flagFor(name) {
  return '--' + name.replace(/_/g, '-');
}

function buildArgs() {
  const spec = COMMANDS[currentKey];
  const args = [];
  const positionals = [];
  const flags = [];
  for (const f of spec.fields) {
    const el = document.getElementById('field_' + f.name);
    if (!el) continue;
    if (f.type === 'bool') {
      if (el.checked) flags.push(flagFor(f.name));
      continue;
    }

    let val = el.value.trim();
    if (val === '') continue;

    // 定位参数（positional）：直接作为位置参数，不加 --flag
    if (f.positional) {
      if (f.type === 'textarea') {
        val.split(/\\s+/).forEach(function(t) { if (t) positionals.push(t); });
      } else {
        positionals.push(val);
      }
      continue;
    }

    // select 默认值与默认相同则跳过（减少噪声）
    if (f.type === 'select' && val === f.default) continue;
    // 文本默认值相同则跳过
    if (f.type === 'text' && val === f.default) continue;

    // 特殊处理：单体系 --force all 不带参数
    if (currentKey === 'submit' && f.name === 'force' && val === 'all') {
      flags.push('--force');
      continue;
    }
    // 批量 --force-stage 需要参数（含 all）
    if (currentKey === 'batch' && f.name === 'force_stage') {
      flags.push('--force-stage', val);
      continue;
    }

    flags.push(flagFor(f.name), val);
  }
  // 位置参数在前，选项在后
  return positionals.concat(flags);
}

function appendLog(kind, val) {
  const log = document.getElementById('log');
  const cls = kind === 'cmd' ? 'log-cmd' : kind === 'ok' ? 'log-ok' : kind === 'warn' ? 'log-warn' : kind === 'fail' ? 'log-fail' : kind === 'meta' ? 'log-meta' : 'log-default';
  log.textContent += val + '\\n';
  log.scrollTop = log.scrollHeight;
}

function clearLog() {
  document.getElementById('log').textContent = '';
}

function saveLog() {
  const text = document.getElementById('log').textContent;
  const blob = new Blob([text], {type: 'text/plain'});
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = 'desmond_run.log';
  a.click();
  URL.revokeObjectURL(url);
}

function setRunning(isRunning) {
  running = isRunning;
  document.getElementById('btn-run').disabled = isRunning;
  document.getElementById('btn-stop').disabled = !isRunning;
  document.getElementById('log-status').textContent = isRunning ? '运行中...' : '空闲';
}

function startLogStream(pid) {
  if (evtSource) { evtSource.close(); evtSource = null; }
  evtSource = new EventSource('/api/log?pid=' + encodeURIComponent(pid));
  evtSource.onmessage = function(e) {
    try {
      const data = JSON.parse(e.data);
      const [kind, val] = data;
      appendLog(kind, val);
      if (kind === 'exit') {
        setRunning(false);
        evtSource.close();
        evtSource = null;
      }
    } catch (err) {
      // ignore parse errors
    }
  };
  evtSource.onerror = function() {
    if (evtSource) { evtSource.close(); evtSource = null; }
  };
}

async function onRun() {
  if (running) return;
  const args = buildArgs();
  try {
    const res = await fetch('/api/run', {
      method: 'POST',
      headers: {'Content-Type': 'application/json; charset=utf-8'},
      body: JSON.stringify({cmd: currentKey, args: args})
    });
    const result = await res.json();
    if (!res.ok) {
      alert(result.error || '启动失败');
      return;
    }
    currentPid = result.pid;
    clearLog();
    appendLog('cmd', '$ ' + (currentKey || '') + ' ' + args.join(' '));
    setRunning(true);
    startLogStream(currentPid);
  } catch (err) {
    alert('请求失败：' + err);
  }
}

function onStop() {
  if (!currentPid) return;
  fetch('/api/stop/' + encodeURIComponent(currentPid), {method: 'POST'})
    .then(() => {
      appendLog('meta', '正在停止进程...');
    });
}

function showHelp() {
  const help = `
<h3>使用说明</h3>
<p>本页面是 <code>bin/desmond-*</code> 命令的 Web 封装，运行在集群登录节点上，所有计算由 PBS 作业完成。</p>
<h4>推荐流程</h4>
<ol>
<li><b>环境检查</b>：确认 qsub/qstat/license 正常。</li>
<li><b>GPU 冒烟</b>：提交小作业验证 GPU/license。</li>
<li><b>初始化工作区</b>：选择工作区并扫描复合物生成体系配置。</li>
<li><b>批量提交</b>：指向 systems/ 目录或若干 .conf 一次性提交。</li>
<li><b>状态查看</b>：查看当前阶段、ETA 与告警。</li>
<li><b>收集结果</b>：汇总 RMSD 图与 MM-GBSA 表到 results/。</li>
</ol>
<h4>参数说明</h4>
<ul>
<li><b>--from</b>：起始阶段 prep/min/md/analysis/mmgbsa。</li>
<li><b>--force / --force-stage</b>：留空不强制；all=全部重跑；或指定某阶段。</li>
<li><b>目录/文件路径</b>：请填写集群上的<b>绝对路径</b>（浏览器无法直接访问服务器文件系统）。</li>
<li><b>停止</b>：只终止当前脚本进程，已提交到 PBS 队列的作业需用 <code>qdel</code> 删除。</li>
</ul>
<h4>依赖</h4>
<p>仅需 Python 3 标准库，无需 tkinter/Tcl/Tk，也无需第三方包。</p>
  `;
  document.getElementById('help-content').innerHTML = help;
  document.getElementById('help-modal').style.display = 'flex';
}

window.addEventListener('DOMContentLoaded', loadCommands);
</script>
</body>
</html>
"""


# ---------------------------------------------------------------------------
# 入口
# ---------------------------------------------------------------------------
def main():
    parser = argparse.ArgumentParser(description="Desmond MD 流水线 Web 图形界面")
    parser.add_argument("--root", default="", help="流水线根目录（默认取本脚本所在目录）")
    parser.add_argument("--port", type=int, default=8080, help="HTTP 监听端口（默认 8080）")
    parser.add_argument("--bind", default="0.0.0.0", help="监听地址（默认 0.0.0.0）")
    args = parser.parse_args()

    global PIPELINE_ROOT, BIN_DIR
    if args.root:
        PIPELINE_ROOT = os.path.abspath(args.root)
    BIN_DIR = os.path.join(PIPELINE_ROOT, "bin")

    if not os.path.isdir(BIN_DIR):
        sys.stderr.write("警告：未在 %s 下找到 bin/ 目录。请用 --root 指定正确的流水线根目录。\n" % PIPELINE_ROOT)

    server = ThreadingHTTPServer((args.bind, args.port), Handler)
    print("Desmond Web 界面已启动： http://%s:%d" % (args.bind, args.port))
    print("流水线根目录： %s" % PIPELINE_ROOT)
    print("按 Ctrl+C 停止服务器。")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        print("服务器已停止。")


if __name__ == "__main__":
    main()
