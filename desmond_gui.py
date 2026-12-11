#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Desmond MD 批量流水线图形界面（Tkinter）。

本程序是 bin/desmond-* 这组命令的图形化封装，运行在 CentOS 7 登录节点上
（通过 VNC 桌面）。所有实际工作仍由原有 shell 脚本完成，本程序只负责：

  * 收集参数并拼装命令行；
  * 在后台线程中执行脚本，实时显示输出；
  * 提供运行 / 停止 / 清屏 / 保存日志等操作。

依赖：Python 3 标准库（tkinter）。无需任何第三方包。
CentOS 7 上如缺少 tkinter，安装：sudo yum install -y python3-tkinter

用法：
    python3 desmond_gui.py                # 自动探测流水线根目录
    python3 desmond_gui.py --root /path   # 手动指定流水线根目录
或使用同目录的启动脚本： ./run_gui.sh
"""

import os
import sys
import signal
import subprocess
import threading
import queue
import argparse

try:
    import tkinter as tk
    from tkinter import ttk, filedialog, messagebox
    from tkinter.scrolledtext import ScrolledText
except Exception as exc:  # pragma: no cover - 环境缺失时给出清晰提示
    sys.stderr.write(
        "无法导入 tkinter：%s\n"
        "请在 CentOS 7 上安装： sudo yum install -y python3-tkinter tk\n"
        "并确认通过 VNC 桌面运行（需要可用的 DISPLAY）。\n" % exc
    )
    raise SystemExit(1)


# ---------------------------------------------------------------------------
# 命令定义
# ---------------------------------------------------------------------------
# 每个命令映射到 bin/desmond-<key>。
COMMANDS = [
    ("check",   "环境检查",     "desmond-check：登录节点环境自检"),
    ("smoke",   "GPU 冒烟",     "desmond-smoke：GPU/license/环境冒烟测试"),
    ("init",    "初始化工作区", "desmond-init：创建工作区并批量生成体系配置"),
    ("systems", "生成体系",     "desmond-systems：扫描结构批量生成 systems/*.conf"),
    ("submit",  "单体系提交",   "desmond-submit：提交一个体系的 PBS 依赖链"),
    ("batch",   "批量提交",     "desmond-batch：批量提交多个体系"),
    ("status",  "状态查看",     "desmond-status：查看当前阶段/ETA/告警"),
    ("results", "收集结果",     "desmond-results：汇总 RMSD 图与 MM-GBSA 表"),
    ("root",    "当前根目录",   "desmond-root：打印实际生效的工作区根目录"),
]

STAGE_CHOICES = ["prep", "min", "md", "analysis", "mmgbsa"]
FORCE_SINGLE_CHOICES = ["", "prepwizard", "setup", "min", "md", "analysis", "mmgbsa", "all"]
FORCE_BATCH_CHOICES = ["", "prepwizard", "setup", "min", "md", "analysis", "mmgbsa", "all"]

# 日志配色（按行内容分类）
TAG_RULES = [
    ("cmd",  ("$ ",)),
    ("ok",   ("[OK]", "[PASS]", "SMOKE_OK", "SUCCESS", "完成")),
    ("warn", ("[WARN]", "WARNING", "警告")),
    ("fail", ("[FAIL]", "[ERROR]", "FATAL", "fatal", "Traceback", "Error:", "error:")),
    ("meta", ("[EXIT", "已停止", "进程被")),
]


# ---------------------------------------------------------------------------
# 滚动容器
# ---------------------------------------------------------------------------
class ScrollableFrame(ttk.Frame):
    """带垂直滚动条的容器，用于容纳较长的参数表单。"""

    def __init__(self, master, **kwargs):
        ttk.Frame.__init__(self, master, **kwargs)
        self.canvas = tk.Canvas(self, highlightthickness=0, borderwidth=0)
        self.scrollbar = ttk.Scrollbar(self, orient="vertical", command=self.canvas.yview)
        self.inner = ttk.Frame(self.canvas)

        self._win = self.canvas.create_window((0, 0), window=self.inner, anchor="nw")
        self.canvas.configure(yscrollcommand=self.scrollbar.set)

        self.canvas.pack(side="left", fill="both", expand=True)
        self.scrollbar.pack(side="right", fill="y")

        self.inner.bind("<Configure>", self._on_inner_configure)
        self.canvas.bind("<Configure>", self._on_canvas_configure)
        self.canvas.bind_all("<MouseWheel>", self._on_mousewheel, add="+")
        self.canvas.bind_all("<Button-4>", self._on_mousewheel, add="+")
        self.canvas.bind_all("<Button-5>", self._on_mousewheel, add="+")

    def _on_inner_configure(self, _event):
        self.canvas.configure(scrollregion=self.canvas.bbox("all"))

    def _on_canvas_configure(self, event):
        self.canvas.itemconfigure(self._win, width=event.width)

    def _on_mousewheel(self, event):
        # 仅在指针位于本容器内时滚动，避免抢占其它区域
        widget = event.widget
        try:
            wx = widget.winfo_rootx()
            wy = widget.winfo_rooty()
        except Exception:
            return
        if not (self.canvas.winfo_rootx() <= wx <= self.canvas.winfo_rootx() + self.canvas.winfo_width()):
            return
        if getattr(event, "num", None) == 4:
            self.canvas.yview_scroll(-1, "units")
        elif getattr(event, "num", None) == 5:
            self.canvas.yview_scroll(1, "units")
        else:
            self.canvas.yview_scroll(int(-1 * (event.delta / 120)), "units")


# ---------------------------------------------------------------------------
# 主应用
# ---------------------------------------------------------------------------
class DesmondGui(tk.Tk):
    def __init__(self, pipeline_root):
        tk.Tk.__init__(self)
        self.pipeline_root = pipeline_root
        self.bin_dir = os.path.join(pipeline_root, "bin")

        self.title("Desmond MD 批量流水线 · 图形界面")
        self.geometry("1180x800")
        self.minsize(980, 620)

        self._setup_style()

        # 运行状态
        self._proc = None
        self._queue = None
        self._running = False
        self._run_buttons = []        # 需要在运行时禁用的按钮
        self._current_name = None

        # 当前表单的构造器：返回 (frame, args_fn, cwd_fn, env_fn)
        self._form_builder = None

        self._build_layout()
        self.refresh_info()
        self.show_command("check")

    # -- 样式 ---------------------------------------------------------------
    def _setup_style(self):
        style = ttk.Style(self)
        try:
            style.theme_use("clam")
        except tk.TclError:
            pass
        style.configure("Header.TLabel", font=("TkDefaultFont", 14, "bold"))
        style.configure("Sub.TLabel", foreground="#555")
        style.configure("Nav.TButton", anchor="w", padding=(10, 7))
        style.configure("NavActive.TButton", anchor="w", padding=(10, 7),
                        font=("TkDefaultFont", 10, "bold"))
        style.configure("Run.TButton", padding=(14, 6), font=("TkDefaultFont", 10, "bold"))
        style.configure("Stop.TButton", padding=(14, 6))
        style.configure("Group.TLabelframe.Label", font=("TkDefaultFont", 10, "bold"))

    # -- 顶层布局 -----------------------------------------------------------
    def _build_layout(self):
        # 顶部信息条
        top = ttk.Frame(self, padding=(12, 8))
        top.pack(side="top", fill="x")

        ttk.Label(top, text="Desmond MD 批量流水线", style="Header.TLabel").grid(
            row=0, column=0, sticky="w")
        self.info_label = ttk.Label(top, text="", style="Sub.TLabel", justify="left")
        self.info_label.grid(row=1, column=0, sticky="w", pady=(2, 0))

        btns = ttk.Frame(top)
        btns.grid(row=0, column=1, rowspan=2, sticky="e")
        top.columnconfigure(0, weight=1)
        ttk.Button(btns, text="刷新信息", command=self.refresh_info).pack(side="left", padx=4)
        ttk.Button(btns, text="帮助", command=self.show_help).pack(side="left", padx=4)

        ttk.Separator(self, orient="horizontal").pack(side="top", fill="x")

        # 主体：左侧导航 + 右侧内容
        body = ttk.Frame(self, padding=(10, 8))
        body.pack(side="top", fill="both", expand=True)

        nav = ttk.Frame(body, width=170)
        nav.pack(side="left", fill="y")
        nav.pack_propagate(False)

        ttk.Label(nav, text="操作", style="Group.TLabelframe.Label").pack(anchor="w", pady=(0, 6))
        self._nav_buttons = {}
        for key, label, _desc in COMMANDS:
            b = ttk.Button(nav, text=label, style="Nav.TButton",
                           command=lambda k=key: self.show_command(k))
            b.pack(fill="x", pady=1)
            self._nav_buttons[key] = b

        content = ttk.Frame(body, padding=(12, 0, 0, 0))
        content.pack(side="left", fill="both", expand=True)

        # 命令标题 + 控制按钮
        head = ttk.Frame(content)
        head.pack(side="top", fill="x", pady=(0, 6))
        self.cmd_title = ttk.Label(head, text="", style="Header.TLabel")
        self.cmd_title.pack(side="left")
        self.cmd_desc = ttk.Label(head, text="", style="Sub.TLabel")
        self.cmd_desc.pack(side="left", padx=(10, 0))

        ctrl = ttk.Frame(head)
        ctrl.pack(side="right")
        self.run_btn = ttk.Button(ctrl, text="▶ 运行", style="Run.TButton",
                                  command=self.on_run)
        self.run_btn.pack(side="left", padx=4)
        self.stop_btn = ttk.Button(ctrl, text="■ 停止", style="Stop.TButton",
                                   command=self.on_stop, state="disabled")
        self.stop_btn.pack(side="left", padx=4)

        # 表单区（可滚动）
        self.form_container = ScrollableFrame(content)
        self.form_container.pack(side="top", fill="both", expand=True)

        # 日志区
        log_head = ttk.Frame(content)
        log_head.pack(side="top", fill="x", pady=(8, 2))
        ttk.Label(log_head, text="运行日志", style="Group.TLabelframe.Label").pack(side="left")
        self.status_label = ttk.Label(log_head, text="空闲", style="Sub.TLabel")
        self.status_label.pack(side="left", padx=(10, 0))
        ttk.Button(log_head, text="复制", command=self.copy_log).pack(side="right", padx=3)
        ttk.Button(log_head, text="保存", command=self.save_log).pack(side="right", padx=3)
        ttk.Button(log_head, text="清空", command=self.clear_log).pack(side="right", padx=3)

        self.log = ScrolledText(content, height=16, wrap="word", font=("Monospace", 9))
        self.log.pack(side="top", fill="both", expand=True)
        self.log.configure(state="disabled")
        for tag, color in [("default", "#1a1a1a"), ("cmd", "#0b5cad"), ("ok", "#1a7f37"),
                           ("warn", "#b26a00"), ("fail", "#c0392b"), ("meta", "#666666")]:
            self.log.tag_configure(tag, foreground=color)

    # -- 信息刷新 -----------------------------------------------------------
    def refresh_info(self):
        host = _try_capture(["hostname"]) or "?"
        root = _try_capture([os.path.join(self.bin_dir, "desmond-root")])
        schro = os.environ.get("SCHRODINGER", "")
        schro_ok = bool(schro) and os.path.exists(os.path.join(schro, "run"))
        if not schro:
            schro_desc = "未设置 SCHRODINGER（由 config.sh 决定）"
        elif schro_ok:
            schro_desc = "%s (已找到)" % schro
        else:
            schro_desc = "%s (未找到 run)" % schro
        info = (
            "主机: {host}    Python: {py}\n"
            "流水线根目录: {root}\n"
            "当前工作区 (desmond-root): {work}\n"
            "Schrödinger: {schro}"
        ).format(
            host=host, py=sys.version.split()[0], root=self.pipeline_root,
            work=root or "（未解析；可用下方工作区字段显式指定）",
            schro=schro_desc,
        )
        self.info_label.configure(text=info)

    # -- 切换命令 -----------------------------------------------------------
    def show_command(self, key):
        if self._running:
            messagebox.showinfo("正在运行", "请等待当前任务结束或先点击“停止”。")
            return
        # 高亮导航
        for k, b in self._nav_buttons.items():
            b.configure(style="NavActive.TButton" if k == key else "Nav.TButton")
        desc = dict((k, d) for k, _l, d in COMMANDS)[key]
        self.cmd_title.configure(text=dict((k, l) for k, l, _d in COMMANDS)[key])
        self.cmd_desc.configure(text=desc)
        self._current_name = key

        # 清空旧表单
        for child in self.form_container.inner.winfo_children():
            child.destroy()

        parent = self.form_container.inner
        self._form_builder = self._builders()[key](parent)
        self.form_container.canvas.yview_moveto(0)

    # -- 表单构造器集合 -----------------------------------------------------
    def _builders(self):
        return {
            "check": self._form_check,
            "smoke": self._form_smoke,
            "init": self._form_init,
            "systems": self._form_systems,
            "submit": self._form_submit,
            "batch": self._form_batch,
            "status": self._form_status,
            "results": self._form_results,
            "root": self._form_root,
        }

    # 通用小部件
    def _row_entry(self, parent, row, label, default="", help=None, width=46):
        ttk.Label(parent, text=label).grid(row=row, column=0, sticky="w", padx=(0, 10), pady=4)
        var = tk.StringVar(value=default)
        w = ttk.Entry(parent, textvariable=var, width=width)
        w.grid(row=row, column=1, sticky="w", pady=4)
        if help:
            ttk.Label(parent, text=help, style="Sub.TLabel").grid(
                row=row, column=2, sticky="w", padx=(10, 0))
        return var, w

    def _row_dir(self, parent, row, label, default="", help=None, width=46):
        ttk.Label(parent, text=label).grid(row=row, column=0, sticky="w", padx=(0, 10), pady=4)
        var = tk.StringVar(value=default)
        w = ttk.Entry(parent, textvariable=var, width=width)
        w.grid(row=row, column=1, sticky="w", pady=4)
        ttk.Button(parent, text="浏览…",
                   command=lambda v=var: self._pick_dir(v)).grid(
            row=row, column=2, sticky="w", padx=(6, 0))
        if help:
            ttk.Label(parent, text=help, style="Sub.TLabel").grid(
                row=row, column=3, sticky="w", padx=(10, 0))
        return var, w

    def _row_file(self, parent, row, label, default="", help=None, width=46):
        ttk.Label(parent, text=label).grid(row=row, column=0, sticky="w", padx=(0, 10), pady=4)
        var = tk.StringVar(value=default)
        w = ttk.Entry(parent, textvariable=var, width=width)
        w.grid(row=row, column=1, sticky="w", pady=4)
        ttk.Button(parent, text="选择…",
                   command=lambda v=var: self._pick_file(v)).grid(
            row=row, column=2, sticky="w", padx=(6, 0))
        if help:
            ttk.Label(parent, text=help, style="Sub.TLabel").grid(
                row=row, column=3, sticky="w", padx=(10, 0))
        return var, w

    def _row_check(self, parent, row, label, default=False, help=None):
        ttk.Label(parent, text=label).grid(row=row, column=0, sticky="w", padx=(0, 10), pady=4)
        var = tk.BooleanVar(value=default)
        ttk.Checkbutton(parent, variable=var).grid(row=row, column=1, sticky="w", pady=4)
        if help:
            ttk.Label(parent, text=help, style="Sub.TLabel").grid(
                row=row, column=2, sticky="w", padx=(10, 0))
        return var

    def _row_combo(self, parent, row, label, choices, default="", help=None):
        ttk.Label(parent, text=label).grid(row=row, column=0, sticky="w", padx=(0, 10), pady=4)
        var = tk.StringVar(value=default)
        w = ttk.Combobox(parent, textvariable=var, values=choices, width=20)
        if choices and all(c in STAGE_CHOICES + FORCE_SINGLE_CHOICES for c in choices):
            w.configure(state="readonly")
        w.grid(row=row, column=1, sticky="w", pady=4)
        if help:
            ttk.Label(parent, text=help, style="Sub.TLabel").grid(
                row=row, column=2, sticky="w", padx=(10, 0))
        return var, w

    def _pick_dir(self, var):
        d = filedialog.askdirectory(initialdir=var.get() or self._default_work_root())
        if d:
            var.set(d)

    def _pick_file(self, var):
        f = filedialog.askopenfilename(
            initialdir=os.path.dirname(var.get()) or self._default_work_root(),
            filetypes=[("配置文件", "*.conf"), ("所有文件", "*")])
        if f:
            var.set(f)

    def _default_work_root(self):
        return _try_capture([os.path.join(self.bin_dir, "desmond-root")]) or self.pipeline_root

    # 生成体系相关字段（init 与 systems 共用）
    def _build_generation_fields(self, parent, start_row):
        g = {}
        r = start_row
        if start_row == 0:
            ttk.Label(parent, text="输入与发现", style="Group.TLabelframe.Label").grid(
                row=r, column=0, columnspan=3, sticky="w", pady=(2, 2)); r += 1
        g["input_dir"], _ = self._row_dir(parent, r, "输入目录 --input-dir",
                                          self._default_work_root(),
                                          "扫描该目录下的 *.pdb/*.mae/*.maegz"); r += 1
        g["manifest"], _ = self._row_file(parent, r, "清单文件 --manifest",
                                          "", "显式列出结构文件（与输入目录互斥）"); r += 1
        g["recursive"] = self._row_check(parent, r, "递归扫描 --recursive",
                                         False, "扫描子目录"); r += 1
        g["ligand_chain"], _ = self._row_entry(parent, r, "配体链 --ligand-chain",
                                               "", "留空自动检测", width=12); r += 1
        g["ligand_resname"], _ = self._row_entry(parent, r, "配体残基名 --ligand-resname",
                                                 "", "逗号分隔", width=20); r += 1
        g["ligand_asl"], _ = self._row_entry(parent, r, "配体 ASL --ligand-asl",
                                             "", "复杂情况用 ASL"); r += 1
        g["ligand_regex"], _ = self._row_entry(parent, r, "文件名正则 --ligand-regex",
                                               "", "从文件名提取配体名", width=28); r += 1
        g["structure_field"], _ = self._row_combo(
            parent, r, "结构字段 --structure-field", ["input", "prepared"], "input",
            "prepared 仅支持 MAE/maegz"); r += 1
        g["name_template"], _ = self._row_entry(parent, r, "命名模板 --name-template",
                                                "{stem}", "字段: {stem} {target} {ligand} {index}",
                                                width=28); r += 1
        g["target"], _ = self._row_entry(parent, r, "target --target", "",
                                         "供 {target} 用", width=20); r += 1
        g["ligand_name_source"], _ = self._row_entry(
            parent, r, "配体名来源 --ligand-name-source", "filename,resname,index",
            "优先级列表", width=28); r += 1
        g["name_conflict"], _ = self._row_combo(
            parent, r, "命名冲突 --name-conflict", ["error", "suffix"], "error"); r += 1
        g["on_existing"], _ = self._row_combo(
            parent, r, "已存在时 --on-existing", ["skip", "overwrite", "error"], "skip"); r += 1
        g["dry_run"] = self._row_check(parent, r, "仅预览 --dry-run", False,
                                       "不写入任何配置"); r += 1
        return g, r

    def _gen_args(self, g, include_dry=True):
        args = []
        def add_text(flag, key, default=""):
            val = g[key].get().strip()
            if val and val != default:
                args.extend([flag, val])
        val = g["input_dir"].get().strip()
        if val:
            args.extend(["--input-dir", val])
        val = g["manifest"].get().strip()
        if val:
            args.extend(["--manifest", val])
        if g["recursive"].get():
            args.append("--recursive")
        for flag, key in [("--ligand-chain", "ligand_chain"),
                          ("--ligand-resname", "ligand_resname"),
                          ("--ligand-asl", "ligand_asl"),
                          ("--ligand-regex", "ligand_regex"),
                          ("--target", "target")]:
            val = g[key].get().strip()
            if val:
                args.extend([flag, val])
        if g["structure_field"].get() and g["structure_field"].get() != "input":
            args.extend(["--structure-field", g["structure_field"].get()])
        val = g["name_template"].get().strip()
        if val and val != "{stem}":
            args.extend(["--name-template", val])
        val = g["ligand_name_source"].get().strip()
        if val and val != "filename,resname,index":
            args.extend(["--ligand-name-source", val])
        if g["name_conflict"].get() and g["name_conflict"].get() != "error":
            args.extend(["--name-conflict", g["name_conflict"].get()])
        if g["on_existing"].get() and g["on_existing"].get() != "skip":
            args.extend(["--on-existing", g["on_existing"].get()])
        if include_dry and g["dry_run"].get():
            args.append("--dry-run")
        return args

    # --- 各命令表单 ---
    def _form_check(self, parent):
        ttk.Label(parent, text="在登录节点检查 qsub/qstat/license/环境（无参数）。",
                  style="Sub.TLabel").grid(row=0, column=0, sticky="w", pady=4)
        return (lambda: [], None, None)

    def _form_smoke(self, parent):
        ttk.Label(parent, text="提交一个 GPU 冒烟作业，验证 GPU/license/环境（无参数）。",
                  style="Sub.TLabel").grid(row=0, column=0, sticky="w", pady=4)
        return (lambda: [], None, None)

    def _form_root(self, parent):
        ttk.Label(parent, text="打印当前目录/环境下实际生效的工作区根目录（无参数）。",
                  style="Sub.TLabel").grid(row=0, column=0, sticky="w", pady=4)
        return (lambda: [], None, None)

    def _form_init(self, parent):
        g = {}
        r = 0
        ttk.Label(parent, text="工作区", style="Group.TLabelframe.Label").grid(
            row=r, column=0, columnspan=3, sticky="w", pady=(2, 2)); r += 1
        g["work_root"], _ = self._row_dir(parent, r, "工作区 --work-root",
                                          self._default_work_root(),
                                          "留空则用当前目录"); r += 1
        g["force"] = self._row_check(parent, r, "允许不安全位置 --force",
                                     False, "源码树/HOME/等"); r += 1
        g["no_bashrc"] = self._row_check(parent, r, "不改 ~/.bashrc --no-bashrc",
                                         False); r += 1
        g["no_systems"] = self._row_check(parent, r, "不生成体系 --no-systems",
                                          False, "仅创建工作区布局"); r += 1
        gen, r = self._build_generation_fields(parent, r + 1)

        def get_args():
            args = []
            wr = g["work_root"].get().strip()
            if wr:
                args.extend(["--work-root", wr])
            if g["force"].get():
                args.append("--force")
            if g["no_bashrc"].get():
                args.append("--no-bashrc")
            if g["no_systems"].get():
                args.append("--no-systems")
            else:
                args.extend(self._gen_args(gen))
            return args

        def get_cwd():
            return g["work_root"].get().strip() or None

        return (get_args, get_cwd, None)

    def _form_systems(self, parent):
        gen, r = self._build_generation_fields(parent, 0)

        def get_args():
            return self._gen_args(gen)

        def get_cwd():
            return gen["input_dir"].get().strip() or None

        return (get_args, get_cwd, None)

    def _form_submit(self, parent):
        v = {}
        r = 0
        v["conf"], _ = self._row_file(parent, r, "体系配置 <system.conf>", "",
                                      "必填，systems/<name>.conf"); r += 1
        v["dry_run"] = self._row_check(parent, r, "仅预览 --dry-run", False,
                                       "渲染 PBS 但不提交"); r += 1
        v["from_stage"], _ = self._row_combo(
            parent, r, "起始阶段 --from", [""] + STAGE_CHOICES, "",
            "留空=prep"); r += 1
        v["force"], _ = self._row_combo(
            parent, r, "强制重跑 --force", FORCE_SINGLE_CHOICES, "",
            "留空=不强制，all=全部"); r += 1
        v["restart_md"] = self._row_check(parent, r, "续跑 MD --restart-md", False,
                                          "实验性，2021-2 不可靠"); r += 1
        v["no_analysis"] = self._row_check(parent, r, "不做分析 --no-analysis", False); r += 1
        v["no_mmgbsa"] = self._row_check(parent, r, "不做 MM-GBSA --no-mmgbsa", False); r += 1

        def get_args():
            args = []
            conf = v["conf"].get().strip()
            if conf:
                args.append(conf)
            if v["dry_run"].get():
                args.append("--dry-run")
            fs = v["from_stage"].get().strip()
            if fs:
                args.extend(["--from", fs])
            f = v["force"].get().strip()
            if f == "all":
                args.append("--force")
            elif f:
                args.extend(["--force", f])
            if v["restart_md"].get():
                args.append("--restart-md")
            if v["no_analysis"].get():
                args.append("--no-analysis")
            if v["no_mmgbsa"].get():
                args.append("--no-mmgbsa")
            return args

        def check():
            if not v["conf"].get().strip():
                return "请填写或选择体系配置文件 (system.conf)。"
            return None

        return (get_args, None, check)

    def _form_batch(self, parent):
        v = {}
        r = 0
        ttk.Label(parent, text="要提交的体系", style="Group.TLabelframe.Label").grid(
            row=r, column=0, columnspan=3, sticky="w", pady=(2, 2)); r += 1
        ttk.Label(parent, text="路径（目录或 .conf，可多行/空白分隔）").grid(
            row=r, column=0, sticky="nw", padx=(0, 10), pady=4)
        v["paths"] = tk.Text(parent, height=4, width=52, wrap="word")
        v["paths"].grid(row=r, column=1, sticky="w", pady=4)
        ttk.Button(parent, text="选择目录…",
                   command=lambda: self._insert_text(v["paths"], self._pick_dir_value())
                   ).grid(row=r, column=2, sticky="w", padx=(6, 0))
        r += 1
        ttk.Button(parent, text="选择 .conf…",
                   command=lambda: self._insert_text(v["paths"], self._pick_file_value())
                   ).grid(row=r, column=1, sticky="w"); r += 1

        v["dry_run"] = self._row_check(parent, r, "仅预览 --dry-run", False); r += 1
        v["from_stage"], _ = self._row_combo(
            parent, r, "起始阶段 --from", [""] + STAGE_CHOICES, "", "留空=prep"); r += 1
        v["force_stage"], _ = self._row_combo(
            parent, r, "强制重跑 --force-stage", FORCE_BATCH_CHOICES, "",
            "留空=不强制，all=全部"); r += 1
        v["restart_md"] = self._row_check(parent, r, "续跑 MD --restart-md", False); r += 1
        v["no_analysis"] = self._row_check(parent, r, "不做分析 --no-analysis", False); r += 1
        v["no_mmgbsa"] = self._row_check(parent, r, "不做 MM-GBSA --no-mmgbsa", False); r += 1

        def get_args():
            args = []
            for token in v["paths"].get("1.0", "end").split():
                args.append(token)
            if v["dry_run"].get():
                args.append("--dry-run")
            fs = v["from_stage"].get().strip()
            if fs:
                args.extend(["--from", fs])
            fstage = v["force_stage"].get().strip()
            if fstage:
                args.extend(["--force-stage", fstage])
            if v["restart_md"].get():
                args.append("--restart-md")
            if v["no_analysis"].get():
                args.append("--no-analysis")
            if v["no_mmgbsa"].get():
                args.append("--no-mmgbsa")
            return args

        def check():
            if not v["paths"].get("1.0", "end").split():
                return "请填写至少一个体系目录或 .conf 路径。"
            return None

        return (get_args, None, check)

    def _form_status(self, parent):
        v = {}
        r = 0
        v["all"] = self._row_check(parent, r, "显示全部 --all", False,
                                    "列出所有项目"); r += 1
        v["project"], _ = self._row_entry(parent, r, "项目 SYSTEM_NAME / 目录（可选）",
                                          "", "留空=当前目录相关", width=40); r += 1

        def get_args():
            args = []
            if v["all"].get():
                args.append("--all")
            p = v["project"].get().strip()
            if p:
                args.append(p)
            return args

        return (get_args, None, None)

    def _form_results(self, parent):
        v = {}
        r = 0
        v["project"], _ = self._row_entry(parent, r, "项目 SYSTEM_NAME / 目录（可选）",
                                          "", "留空=汇总全部", width=40); r += 1
        def get_args():
            args = []
            p = v["project"].get().strip()
            if p:
                args.append(p)
            return args

        return (get_args, None, None)

    # -- 小工具：插入文本 ---------------------------------------------------
    def _pick_dir_value(self):
        return filedialog.askdirectory(initialdir=self._default_work_root())

    def _pick_file_value(self):
        return filedialog.askopenfilename(
            initialdir=self._default_work_root(),
            filetypes=[("配置文件", "*.conf"), ("所有文件", "*")])

    def _insert_text(self, widget, value):
        if not value:
            return
        cur = widget.get("1.0", "end").strip()
        widget.delete("1.0", "end")
        if cur:
            widget.insert("1.0", cur + "\n" + value)
        else:
            widget.insert("1.0", value)

    # -- 运行 ---------------------------------------------------------------
    def on_run(self):
        if self._running:
            return
        if not self._form_builder:
            return
        get_args, get_cwd, check_fn = self._form_builder
        if check_fn is not None:
            # 允许 check 是"返回错误字符串"或"参数表构造器"两种风格
            try:
                err = check_fn()
            except TypeError:
                err = None
            if err:
                messagebox.showwarning("参数不足", err)
                return

        try:
            args = get_args()
        except Exception as exc:
            messagebox.showerror("参数错误", str(exc))
            return
        cwd = get_cwd() if callable(get_cwd) else None

        name = self._current_name
        script = os.path.join(self.bin_dir, "desmond-" + name)
        if not os.path.exists(script):
            messagebox.showerror("找不到命令", "未找到脚本：\n%s" % script)
            return
        if os.access(script, os.X_OK):
            cmd = [script] + list(args)
        else:
            cmd = ["bash", script] + list(args)

        self._start_process(name, cmd, cwd)

    def _start_process(self, name, cmd, cwd):
        env = os.environ.copy()
        # 让脚本在正确的 cwd 下运行；config.sh 会据此解析工作区。
        # 若目录尚不存在（例如新工作区），退回进程默认 cwd，避免 Popen 失败。
        if cwd and not os.path.isdir(cwd):
            self._append_log("  (目录不存在，改用默认 cwd: %s)" % cwd, "warn")
            cwd = None
        self._set_running(True, name)
        self._append_log("$ %s" % _join_cmd(cmd), "cmd")
        if cwd:
            self._append_log("  (cwd: %s)" % cwd, "meta")

        self._queue = queue.Queue()
        try:
            self._proc = subprocess.Popen(
                cmd, cwd=cwd, env=env,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                universal_newlines=True, bufsize=1,
                start_new_session=True,
            )
        except Exception as exc:
            self._append_log("启动失败：%s" % exc, "fail")
            self._set_running(False, name)
            return

        proc = self._proc
        q = self._queue

        def reader():
            try:
                for line in iter(proc.stdout.readline, ""):
                    q.put(("line", line.rstrip("\n")))
            except Exception as exc:
                q.put(("line", "读取输出出错：%s" % exc))
            finally:
                try:
                    proc.stdout.close()
                except Exception:
                    pass
                proc.wait()
                q.put(("exit", proc.returncode))

        threading.Thread(target=reader, daemon=True).start()
        self.after(40, self._poll_output)

    def _poll_output(self):
        if self._queue is None:
            return
        drained = False
        try:
            while True:
                kind, val = self._queue.get_nowait()
                drained = True
                if kind == "line":
                    self._append_log(val)
                elif kind == "exit":
                    self._finish_process(val)
                    return
        except queue.Empty:
            pass
        self.after(60, self._poll_output)

    def _finish_process(self, code):
        if code == 0:
            self._append_log("== 完成 (退出码 0) ==", "ok")
        elif code is None or code < 0:
            self._append_log("== 已停止 (信号 %s) ==" % code, "meta")
        else:
            self._append_log("== 结束 (退出码 %s) ==" % code, "fail")
        self._proc = None
        self._queue = None
        self._set_running(False, None)

    def on_stop(self):
        if not self._running or self._proc is None:
            return
        self._append_log("正在停止进程…", "meta")
        try:
            os.killpg(os.getpgid(self._proc.pid), signal.SIGTERM)
        except Exception:
            try:
                self._proc.terminate()
            except Exception:
                pass
        # 若 3 秒后仍在，强杀
        self.after(3000, self._force_kill)

    def _force_kill(self):
        proc = self._proc
        if proc is None:
            return
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass

    def _set_running(self, running, name):
        self._running = running
        state = "disabled" if running else "normal"
        self.run_btn.configure(state=state)
        self.stop_btn.configure(state="normal" if running else "disabled")
        for b in self._nav_buttons.values():
            b.configure(state=state)
        if running:
            self.status_label.configure(text="运行中：%s" % name)
        else:
            self.status_label.configure(text="空闲")

    # -- 日志 ---------------------------------------------------------------
    def _classify(self, line):
        for tag, needles in TAG_RULES:
            for n in needles:
                if n in line:
                    return tag
        return "default"

    def _append_log(self, line, tag=None):
        if tag is None:
            tag = self._classify(line)
        self.log.configure(state="normal")
        self.log.insert("end", line + "\n", tag)
        self.log.see("end")
        self.log.configure(state="disabled")

    def clear_log(self):
        self.log.configure(state="normal")
        self.log.delete("1.0", "end")
        self.log.configure(state="disabled")

    def copy_log(self):
        text = self.log.get("1.0", "end").rstrip("\n")
        self.clipboard_clear()
        self.clipboard_append(text)

    def save_log(self):
        path = filedialog.asksaveasfilename(
            defaultextension=".log",
            filetypes=[("日志文件", "*.log"), ("文本文件", "*.txt")])
        if not path:
            return
        try:
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(self.log.get("1.0", "end"))
        except Exception as exc:
            messagebox.showerror("保存失败", str(exc))

    # -- 帮助 ---------------------------------------------------------------
    def show_help(self):
        win = tk.Toplevel(self)
        win.title("帮助")
        win.geometry("720x600")
        txt = ScrolledText(win, wrap="word", font=("TkDefaultFont", 10))
        txt.pack(fill="both", expand=True)
        txt.insert("1.0", HELP_TEXT)
        txt.configure(state="disabled")

    # -- 关闭 ---------------------------------------------------------------
    def on_close(self):
        if self._running and self._proc is not None:
            if not messagebox.askyesno("确认退出", "有任务正在运行，确定退出并终止它？"):
                return
            try:
                os.killpg(os.getpgid(self._proc.pid), signal.SIGTERM)
            except Exception:
                pass
        self.destroy()


# ---------------------------------------------------------------------------
# 辅助函数
# ---------------------------------------------------------------------------
def _try_capture(cmd, timeout=8):
    try:
        out = subprocess.check_output(
            cmd, stderr=subprocess.DEVNULL, timeout=timeout,
            universal_newlines=True)
        return out.strip()
    except Exception:
        return ""


def _join_cmd(cmd):
    parts = []
    for c in cmd:
        if any(ch in c for ch in " \t\"'$`\\") and not c.startswith(("--", "-")):
            parts.append('"%s"' % c)
        else:
            parts.append(c)
    return " ".join(parts)


HELP_TEXT = """Desmond MD 批量流水线 · 图形界面使用说明
==========================================

本程序是 bin/desmond-* 命令的图形化封装，运行在集群登录节点上。
所有计算仍由 PBS 作业完成，界面只负责组装命令行、执行并显示日志。

推荐流程
--------
1) 环境检查 (desmond-check)：确认 qsub/qstat/license 正常。
2) GPU 冒烟 (desmond-smoke)：上传一个小的冒烟作业，验证 GPU 可用。
3) 初始化工作区 (desmond-init)：选择工作区目录，并扫描复合物批量生成配置。
4) 批量提交 (desmond-batch)：指向 systems/ 目录（或若干 .conf）一次性提交。
5) 状态查看 (desmond-status)：查看当前阶段、ETA 与告警。
6) 收集结果 (desmond-results)：汇总 RMSD 图与 MM-GBSA 表到 results/。

各命令参数
----------
· 环境检查 / GPU 冒烟 / 当前根目录：无参数，直接运行。
· 初始化工作区：可设工作区、是否改 ~/.bashrc、是否生成体系；其余为体系生成参数。
· 生成体系：只生成 systems/*.conf，不提交。--dry-run 仅预览。
· 单体系提交：必填一个 system.conf；可选 --from / --force / --dry-run 等。
    --force 留空=不强制；all=重跑全部；或指定某个阶段起重跑。
· 批量提交：可填多个目录/.conf（一行一个或空白分隔）；参数同单体系提交。
· 状态查看：可勾选“显示全部”，或填某个 SYSTEM_NAME / 项目目录。
· 收集结果：可留空汇总全部，或填某个项目。

关于“起始阶段 --from”
    prep|min|md|analysis|mmgbsa  从该阶段开始提交（下游依赖链自动串联）。

关于“强制重跑 --force / --force-stage”
    留空：不强制（默认）。
    all ：从第一阶段全部重跑（旧结果会归档）。
    某阶段：从该阶段及其下游重跑。

运行与停止
----------
· 点击“▶ 运行”在后台执行；日志实时刷新。
· “■ 停止”会向整个进程组发送 SIGTERM，3 秒后若仍存活则 SIGKILL。
   注意：停止只终止本界面启动的脚本进程；已提交到 PBS 队列的作业需用 qdel 删除。

依赖
----
· Python 3（CentOS 7 自带 3.6 即可）。
· tkinter：若缺失，执行 sudo yum install -y python3-tkinter tk
· 通过 VNC 桌面运行（需要可用的 DISPLAY）。
"""


# ---------------------------------------------------------------------------
# 入口
# ---------------------------------------------------------------------------
def main():
    parser = argparse.ArgumentParser(description="Desmond MD 流水线图形界面")
    parser.add_argument("--root", default="", help="流水线根目录（默认取本脚本所在目录）")
    args = parser.parse_args()

    if args.root:
        pipeline_root = os.path.abspath(args.root)
    else:
        pipeline_root = os.path.dirname(os.path.abspath(__file__))

    bin_dir = os.path.join(pipeline_root, "bin")
    if not os.path.isdir(bin_dir):
        sys.stderr.write(
            "警告：未在 %s 下找到 bin/ 目录。请用 --root 指定正确的流水线根目录。\n"
            % pipeline_root)

    app = DesmondGui(pipeline_root)
    app.protocol("WM_DELETE_WINDOW", app.on_close)
    app.mainloop()


if __name__ == "__main__":
    main()
