# elevated-ps — 提权 PowerShell 工具（DeepSeek Harness 插件）

[![](https://img.shields.io/badge/powered_by-dsh-4D6BFE?style=flat-square&logo=deepseek&logoColor=white)](https://github.com/deepseek-ai/deepseek-harness)

一个 [DeepSeek Harness](https://github.com/deepseek-ai/DeepSeek-Harness) Host 插件，给模型增加一个 `elevated_ps` 工具：以**管理员权限**执行 PowerShell 7 脚本，同时保持 Harness 主进程以普通权限运行。

## 为什么需要它

DSH 官方要求**不要以管理员身份启动整个 Harness**（会导致 shell 桥 `spawn ... EACCES`）。但当任务确实需要管理员权限时，就需要一条旁路。本插件采用「普通前端 + 常驻高权限 worker + 文件队列 IPC」的经典模式解决这个矛盾。

## 工作原理

```
DSH Agent（普通权限）
   │  elevated_ps(script, timeoutSec)
   ▼
index.js  ──execFile──▶  elev_run.ps1（普通权限，原子投递）
                              │ 写 .elev/queue/<guid>.ps1
                              ▼
                        常驻 worker（Start-Process -Verb RunAs，High 完整性，隐藏窗口）
                              │ spawn pwsh -File <job.ps1>
                              ▼
                        .elev/done/<guid>.out
                              │ 轮询读取
                              ▼
                        结果回传给模型（含 EXIT=<码>）
```

- **权限隔离**：真正执行脚本的是隐藏的高权限 worker 子进程，DSH 本体始终是普通权限。
- **自动启动**：工具首次调用时若 worker 不在，会自动运行 `elev_boot.ps1` 拉起（弹一次 UAC，需用户点“是”）。
- **安全加固**：队列目录 ACL 剥离 Everyone / Users 写权限，断开继承，只留当前用户 / Administrators / SYSTEM，防止低权限进程投毒提权。
- **原子投递**：先写 `.tmp` 再重命名为 `.ps1`，worker 只认 `.ps1`，避免读到半截脚本。
- **输出限流**：结果超过 1200 行时保留前 1000 + 末 200 行，防止内存/文件爆掉。
- **便携路径**：worker 脚本随插件自带，队列根目录固定到 `%LOCALAPPDATA%\dsh-elevated-ps`，路径全部从插件目录/环境变量推导，无硬编码机器路径。

## 安装

在 DeepSeek Harness 中：**Plugins（插件）→ Add plugin（添加插件）→ 选择本仓库目录**。

或者用命令行（如果你装了 `plugin_manager` 工具）：

```
install_bundle target = <本仓库本地路径>
```

安装后插件行 `elevated-ps` 应显示 `enabled: true` / `active`。新会话的工具列表里即出现 `elevated_ps`。

## 使用

只需用自然语言请求需要管理员权限的操作，模型会自动调用；也可以直接让模型：

```
调用 elevated_ps：
  description: "check admin privileges"
  script: '"ADMIN=" + ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)'
```

返回示例：

```
EXIT=0
ADMIN=True
```

参数：
| 参数 | 必填 | 说明 |
|---|---|---|
| `description` | 是 | 操作的简短描述（UI 显示） |
| `script` | 是 | 要以管理员权限执行的 PowerShell 7 脚本 |
| `timeoutSec` | 否 | 等待 worker 的秒数，默认 120 |

## 配置（可选）

在 bundle 的 `cordis.patch.yml` 行里加 `config` 覆盖默认值：

```yaml
- insert:
    - id: elevated-ps
      name: '@local/elevated-ps'
      config:
        pwshPath: 'C:\\Program Files\\PowerShell\\7\\pwsh.exe'
        elevDir: 'C:\\Users\\<you>\\AppData\\Local\\dsh-elevated-ps'
        timeoutMs: 120000
```

可配置项：`pwshPath`（PS7 路径）、`elevRunPath` / `elevBootPath`（脚本路径）、`elevDir`（队列根目录）、`timeoutMs`（默认等待毫秒）。

## 前置条件

- Windows + PowerShell 7（默认 `C:\Program Files\PowerShell\7\pwsh.exe`）。
- 当前用户有管理员凭据（首次会弹 UAC）。
- DeepSeek Harness（测试版本 0.2.2-rc.5）。

## 限制与信任边界

- worker 单线程：长任务会让后续任务排队等待（不会误判为宕机）；长脚本内部请用 `Start-Job` / `Start-Process` 后台化后立刻返回。
- 任务失败后可通过返回值判断；工具返回结构化 `exitCode` / `truncated` 字段。
- **超时语义**：调用方超时后，未开始执行的任务会因 deadline 过期被丢弃（返回 `EXIT=SKIPPED_EXPIRED`），**不会**在之后被偷偷执行；但已经开始执行的任务无法召回。
- 重启或注销后 worker 消失，下次工具调用会自动尝试重启（需 UAC）。
- 仅 Windows；输出按前 1000 + 末 200 行截断。
- **⚠️ 信任边界**：worker 运行期间，凡是以当前用户身份运行的任何进程（含恶意软件、被劫持的编辑器/浏览器扩展）都可以向队列目录投递脚本并获得管理员执行权限，且**不会再触发 UAC 提示**。这是本插件"免重复授权"设计的固有代价。不要在不信任本机进程的环境里长期保持 worker 运行；用完可结束该进程。
- 队列目录的 ACL 会剥离除"当前用户 / Administrators / SYSTEM"之外的一切写权限，并对 `ELEV_DIR` 做白名单校验（只接受 `%LOCALAPPDATA%\dsh-elevated-ps` 或 `%TEMP%\dsh-elevated-ps`），避免被诱导改写任意目录 ACL。

## 目录结构

```
dsh-elevated-ps/
├── index.js              # 插件入口：注册 elevated_ps 工具，心跳探测 + 惰性启动 worker
├── cordis.patch.yml      # bundle patch
├── package.json
├── icon.svg
├── LICENSE
├── locale/{en,zh}.json   # 插件管理器显示元数据
├── docs/DETAIL.md        # 插件管理器详情页
└── worker/
    ├── elev_boot.ps1     # 启动/恢复 worker（UAC，暂存到无空格路径 + SHA256 校验）
    ├── elev_run.ps1      # 前端：原子投递（含 deadline）+ 等待结果
    └── elev_worker.ps1   # 常驻高权限 worker（单例锁、心跳、ACL 加固、过期校验）
```

worker 通过 `-File <队列脚本路径>` 执行任务（脚本内容不进命令行），并严格 UTF-8 优先、非法序列回退 GBK 解码子进程输出，避免中文乱码。
