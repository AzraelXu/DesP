#!/bin/bash
# 在 CentOS 7 登录节点（VNC 桌面）启动 Desmond MD 流水线图形界面。
#
# 用法：
#   ./run_gui.sh                 # 自动探测流水线根目录
#   ./run_gui.sh --root /path    # 手动指定
#   ./run_gui.sh --help          # 查看图形界面帮助
#
# 依赖：python3 与 tkinter（若缺失： sudo yum install -y python3-tkinter tk）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# 1) 选择 Python 3 解释器
PY=""
for cand in python3 python3.6 python36; do
    if command -v "$cand" >/dev/null 2>&1; then
        if "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3,6) else 1)' >/dev/null 2>&1; then
            PY="$cand"
            break
        fi
    fi
done
if [[ -z "$PY" ]]; then
    echo "错误：未找到 Python 3.6+ 解释器。" >&2
    echo "CentOS 7 可安装： sudo yum install -y python3" >&2
    exit 1
fi

# 2) 检查 tkinter
if ! "$PY" -c 'import tkinter' >/dev/null 2>&1; then
    echo "错误：$PY 缺少 tkinter 模块。" >&2
    echo "请安装： sudo yum install -y python3-tkinter tk" >&2
    exit 1
fi

# 3) 检查图形环境
if [[ -z "${DISPLAY:-}" ]]; then
    echo "提示：未检测到 DISPLAY 环境变量，图形界面可能无法显示。" >&2
    echo "      请确认已在 VNC 桌面会话中运行本脚本。" >&2
fi

echo "使用解释器: $PY ($("$PY" -c 'import sys; print(sys.version.split()[0])'))"
echo "流水线根目录: $SCRIPT_DIR"
echo "启动图形界面…"

exec "$PY" "${SCRIPT_DIR}/desmond_gui.py" --root "$SCRIPT_DIR" "$@"
