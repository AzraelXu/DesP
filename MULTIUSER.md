# 多用户共享安装：新用户快速上手

流水线安装在只读共享目录 `/opt/desmond_md_pipeline`。本页只面向**新用户**，
只列必须执行的命令；参数、输出结构、FAQ 见 **[TUTORIAL.md](TUTORIAL.md)**，
部署/升级见 **[README.md](README.md)**。共享规则见 TUTORIAL §14。

- `SCHRODINGER` 默认是 `/opt/schrodinger2021-2`；只有安装在别处时才需要
  `export SCHRODINGER=...`。
- 以下 `desmond-*` 命令假设当前 shell 已 `source ~/.bashrc`；非交互环境
  （ssh、cron、作业脚本）请用 `/opt/desmond_md_pipeline/bin/desmond-*`。

---

## 1. 三件事不要混淆

| 你要做的事 | 什么时候用 | 在目标目录执行的命令 | 修改 `~/.bashrc`？ |
|---|---|---|---|
| **首次初始化** | 第一次使用，建默认工作区 | `/opt/desmond_md_pipeline/scripts/init_user.sh` | 是；替换指向别处的旧默认需 `--force` |
| **新建工作区** | 已有默认 root，再加一个独立 root | `/opt/desmond_md_pipeline/scripts/init_user.sh --no-bashrc` | 否，也无需 `--force` |
| **切换工作区** | 进入已有 root 跑任务 | `cd /path/to/root`（或 `desmond-use /path/to/root`） | 否，**不要 init** |

> 已有用户（旧版 `export SCH_WORK_ROOT`）：一次性迁移见 **TUTORIAL §2.1**，
> 本页不重复。

---

## 2. 首次初始化（只做一次）

```bash
mkdir -p /path/to/my_work
cd /path/to/my_work
/opt/desmond_md_pipeline/scripts/init_user.sh
unset SCH_WORK_ROOT && source ~/.bashrc
/opt/desmond_md_pipeline/scripts/check_env.sh
```

- 当前 shell 没有 `SCH_WORK_ROOT` 时，直接 `source ~/.bashrc` 即可；
  `unset` 只用于已有旧值的情况。
- 不想修改 shell 配置：加 `--no-bashrc`，之后用
  `/opt/desmond_md_pipeline/bin/desmond-*` 绝对路径；此模式没有
  `desmond-use` 函数。

---

## 3. 新建工作区（可选，可多次）

```bash
# 只建 marker/目录，不改 ~/.bashrc，不需要 --force
mkdir -p /path/to/new_work
cd /path/to/new_work
/opt/desmond_md_pipeline/scripts/init_user.sh --no-bashrc

# 若目录里已有数据，避免自动扫描/生成 systems/*.conf
/opt/desmond_md_pipeline/scripts/init_user.sh --no-bashrc --no-systems
```

- 新 root 由 `.desmond_work_root` marker 自动选中，不需要改变全局默认。
- 不要省掉 `--no-bashrc`：普通 init 在旧默认指向别处时会要求 `--force`，并把
  `~/.bashrc` 的全局默认改成新目录；`--no-bashrc` 不需要 `--force`，但 `/tmp`、
  源码树等不安全位置检查仍保留。

---

## 4. 切换工作区（不要 init）

> 切换前确认当前 shell 没有显式 `SCH_WORK_ROOT`（`echo "$SCH_WORK_ROOT"` 为空）。
> 如果之前用过 `desmond-use` 或手动 `export`，先执行 `unset SCH_WORK_ROOT`；
> 否则环境变量会压过 marker，`cd` 不会切换。

```bash
# 目录：已有工作区；作用域：当前目录
cd /path/to/old_work
desmond-root        # 确认实际生效的 root
desmond-status

# 当前 shell 固定一个 root；作用域：当前 shell
desmond-use /path/to/old_work
unset SCH_WORK_ROOT        # 恢复按目录自动选择

# 单条命令覆盖；作用域：仅这一条命令
SCH_WORK_ROOT=/path/to/old_work desmond-status
```

- `--no-bashrc` 用户没有 `desmond-*` 别名和 `desmond-use`，请改用
  `export SCH_WORK_ROOT=/path/to/old_work`，或直接运行
  `/opt/desmond_md_pipeline/bin/desmond-*`。
- `desmond-results <绝对项目路径>` 仍把汇总写到当前
  `$SCH_WORK_ROOT/results`；跨工作区收结果时请同时指定 `SCH_WORK_ROOT`。
- 切换工作区**不需要、也不要**运行 `init_user.sh`；旧项目留在原 root，不会移动。

### 4.1 辅助命令：`desmond-root` 与 `desmond-use`

```bash
# 查看当前目录/环境下实际生效的工作区（只读）
desmond-root

# 在当前 shell 钉住一个工作区，不改变当前目录
desmond-use /path/to/old_work
desmond-root                 # 确认已切换
desmond-status

# 无参数：从当前目录向上找最近的 .desmond_work_root
cd /path/to/root/projects/my_sys
desmond-use

# 恢复按目录自动切换
unset SCH_WORK_ROOT
```

- `desmond-root`：打印 `config.sh` 解析出的 `SCH_WORK_ROOT`，不修改任何东西。
- `desmond-use [DIR]`：只影响当前 shell；显式 `DIR` 钉住 DIR 本身，无参数时向上找
  marker。它只选择已存在的工作区，**不会创建工作区**；新建用
  `init_user.sh --no-bashrc`。
- 只有 managed block 用户有 `desmond-use`；`--no-bashrc` 用户改用
  `export SCH_WORK_ROOT=/path` 或 `/opt/desmond_md_pipeline/bin/desmond-*`。
- 钉住后 `cd` 不再自动切换；`unset SCH_WORK_ROOT` 恢复。

---

## 5. 配置体系

```bash
# 目录：目标工作区；作用域：永久（写 systems/*.conf）
cd /path/to/your_work_root
desmond-systems --dry-run
desmond-systems --ligand-chain B --overwrite

# 或手工复制模板
cp /opt/desmond_md_pipeline/systems/example.conf.example \
   systems/my_sys.conf
vi systems/my_sys.conf
```

> 交互 shell 里 `SCH_WORK_ROOT` 默认是空的（新 block 不再导出它）；
> 请先 `cd` 到工作区再用相对路径，或用 `desmond-root` 查询实际路径。

最小配置块：

```bash
SYSTEM_NAME="my_sys"
INPUT_STRUCTURE="/absolute/path/to/complex.pdb"
# 已制备结构（仅 MAE/.maegz）：改用 PREPARED_STRUCTURE 跳过 PrepWizard；
# 只设一个，两者都写时 PREPARED_STRUCTURE 优先（只清空冻结配置，不改本文件）。
# PREPARED_STRUCTURE="/absolute/path/to/prepared.mae"
RECEPTOR_ASL="chain A"
LIGAND_ASL="chain B"
MD_TIME_NS=300                 # 总 MD 时长（ns），默认 300
```

常用调整：

| 需求 | 写法 | 说明 |
|---|---|---|
| 调整 MD 总时长 | `MD_TIME_NS=100` | 单位 ns，默认 300；已有完成结果时改此值会改变签名，需在工作区目录重新提交：`desmond-submit systems/my_sys.conf --force md`（见 §6.1、TUTORIAL §4.6） |
| 跳过 PrepWizard | `PREPARED_STRUCTURE="/abs/prepared.maegz"` | 仅 MAE/maegz；不要同时写 `INPUT_STRUCTURE`（两者都写时前者优先） |

细节链接：TUTORIAL §3.1（输入格式）、§4.4（科学参数）、§4.6（签名）、
§13 Q3/Q4。

---

## 6. 检查、提交、监控、结果

```bash
# 目录：任意；作用域：只读 / PBS 作业
desmond-check
desmond-smoke

# 目录：目标工作区（登录节点）；作用域：写项目目录（dry-run 也会写）
cd /path/to/your_work_root
desmond-submit systems/my_sys.conf --dry-run

# 正式提交：prep -> min -> md -> analysis / mmgbsa
desmond-submit systems/my_sys.conf

# 监控与汇总
desmond-status my_sys
desmond-status --all
desmond-results
```

提交必须在**登录节点**执行；脚本检测到 `PBS_JOBID` 会拒绝。

### 6.1 重复跑 MD（不覆盖原结果）

两种做法，按是否需要“两个独立项目”选择。

**A. 新建项目（推荐，原项目完全不动）**

```bash
# 目录：工作区根目录；作用域：永久（新增 systems/*.conf + projects/<新名>/）
cd /path/to/your_work_root
cp systems/my_sys.conf systems/my_sys_rerun1.conf
vi systems/my_sys_rerun1.conf
```

至少改：

```bash
SYSTEM_NAME="my_sys_rerun1"
# 二选一：
INPUT_STRUCTURE="/abs/path/to/complex.mae"
# PREPARED_STRUCTURE="/abs/path/to/prepwizard-out.maegz"   # 跳过 PrepWizard
# MD_TIME_NS=300
# MD_SEED=<原值>       # 想复现原种子时填原值；留空则生成新种子
```

```bash
# 目录：工作区根目录；作用域：写新项目目录
desmond-submit systems/my_sys_rerun1.conf --dry-run
desmond-submit systems/my_sys_rerun1.conf
desmond-status my_sys_rerun1
```

`PREPARED_STRUCTURE` 只跳过 PrepWizard；setup/min/MD 仍会运行。新项目写到
`projects/my_sys_rerun1/`，原 `projects/my_sys/` 不受影响。

**B. 原项目内重跑（旧结果归档，不删除）**

```bash
# 目录：工作区根目录；作用域：写原项目目录
desmond-submit systems/my_sys.conf --force md
```

`--force md` 重跑 md + analysis + mmgbsa；旧目录被重命名为
`...bak.<timestamp>`（`archive_path()` 只 mv，不删除），prep/setup/min 不受影响。
项目里的“当前 MD 结果”会变成新的一次，旧结果仍在 `.bak.<timestamp>` 下。
详见 TUTORIAL §7.2。

| 需求 | 用哪个 |
|---|---|
| 两次 MD 都作为独立项目长期保留 | A |
| 只重跑一次，旧结果归档即可 | B |
| 跳过 PrepWizard 但接受重跑 setup/min | A + `PREPARED_STRUCTURE` |
| 保留原 setup/min，只重跑 MD | B |
| 只重跑 analysis / MM-GBSA | `--force analysis` / `--force mmgbsa` |

不要用 `--force all`，除非确实要连 prep/setup/min 一起重跑。

---

## 7. 快捷命令

| 快捷命令 | 等价脚本 |
|---|---|
| `desmond-init` | `scripts/init_user.sh` |
| `desmond-check` | `scripts/check_env.sh` |
| `desmond-smoke` | `scripts/submit_smoke.sh` |
| `desmond-submit` | `scripts/submit_system.sh` |
| `desmond-batch` | `scripts/submit_batch.sh` |
| `desmond-status` | `scripts/status.sh` |
| `desmond-results` | `scripts/collect_results.sh` |
| `desmond-systems` | `scripts/generate_systems.sh` |
| `desmond-root` | `bin/desmond-root`（打印实际生效的 root） |

`desmond-use` 是 managed `~/.bashrc` 里的 shell 函数（不是脚本），用法见 §4.1。

非交互环境用同一组命令的 `/opt/desmond_md_pipeline/bin/` 版本。

---

*最后更新：2026-12-03*
