# StandLock 状态接入 · 键盘开发 Agent

## 接入目标

让 MBR 上同一 macOS 用户下的键盘桥接程序消费 StandLock 的只读快照。用 `planState` 驱动休息提示，用 `nextBreakAt` 画倒计时，用 `inputIdleSeconds` 表达本机输入活动。需要显示推迟次数时，读取 `postponeCount`。工作指示统一使用 `work`。连续工作时长使用 `continuousWorkStartedAt`，不由工作循环转换推算。

## 数据源

MBR 于 2026-11-20 验收 StandLock Fork Preview 0.17.0 Build 37（`a282dca`）。在「设置 › 通用 › 共享本机状态」开启后，文件会出现。

| 环境 | JSON 路径 | macOS 分布式通知 |
|---|---|---|
| MBR 试用版 | `~/Library/Application Support/com.yagizdokumaci.standlock.debug/LocalStatus/status.json` | `com.yagizdokumaci.standlock.debug.localStatusDidChange` |
| Fork Release 构建 | `~/Library/Application Support/com.yagizdokumaci.standlock/LocalStatus/status.json` | `com.yagizdokumaci.standlock.localStatusDidChange` |

将目标环境作为桥接程序的路径配置。展开 `~` 为桥接程序运行账户的主目录。数据目录由 macOS 用户拥有，供同一账户下的本机进程读取。

## JSON 契约

```json
{
  "schemaVersion": 2,
  "updatedAt": "2026-11-19T14:45:03Z",
  "planState": "work",
  "nextBreakAt": "2026-11-20T01:45:00Z",
  "postponeCount": 0,
  "inputIdleSeconds": 0.936,
  "continuousWorkStartedAt": "2026-11-19T13:45:03Z"
}
```

| 字段 | 类型与用法 |
|---|---|
| `schemaVersion` | 整数 `2`。读取器必须支持并校验版本 2，不得按 v1 解析。 |
| `updatedAt` | ISO 8601 UTC 时间。用当前时间减去它计算快照年龄，超过 15 秒视为过期。 |
| `planState` | 见下表。用于键盘的计划提示。 |
| `nextBreakAt` | ISO 8601 UTC 时间或 `null`。存在时，用 `max(0, nextBreakAt - now)` 计算剩余时间。允许跨天。 |
| `postponeCount` | 非负整数。本次普通休息的手动推迟次数，等待和重现时均保留，本轮结束后归零。早期 v1 快照省略该字段时，省略次数提示。 |
| `inputIdleSeconds` | 非负秒数，可能有小数，取不到时为 `null`。它反映快照采样时距最近一次 macOS 输入的时间。工作、休息和推迟期间均可能有输入或空闲。 |
| `continuousWorkStartedAt` | ISO 8601 UTC 时间或 `null`。当前连续工作段的起点。普通计划为 `paused` 或 `deferred` 时保留原起点，为 `inactive` 或 Pomodoro 会话期间为 `null`。 |

| `planState` | 语义 |
|---|---|
| `work` | 普通计划处于工作时段。 |
| `break` | 普通计划的休息画面正在显示。 |
| `postponed` | 用户已按「推迟」，本轮休息待重现。重现时间可以出现、变化或清空，状态保持 `postponed`。 |
| `deferred` | 普通计划的休息因检测条件自动延后，等待重新判断。 |
| `paused` | 普通排程被手动暂停。 |
| `inactive` | 当前没有运行中的普通计划阶段。固定计划窗口外可能有未来提醒。不定时工作等待开工或 Pomodoro 会话期间，`nextBreakAt` 为空。 |

## 连续工作段

连续工作段与工作循环分开。跳过休息后可以开始下一轮工作，但连续工作段仍从第一次普通工作的起点计算。

`continuousWorkStartedAt` 非空时，先计算它与 `now` 的非负时间差。时间差不是秒时先换算为秒，再乘 1000，得到固件消费的连续工作毫秒数。以下公式中的时间差以秒计：

```text
work_ms = max(0, now - continuousWorkStartedAt) * 1000
```

不要用 `nextBreakAt` 或 `planState` 的转换推算这个时长。成功完成休息和跳过休息都可能出现 `break` 到 `work` 的转换。只要起点非空，墙钟时长就随 `now` 继续增长。`paused` 和 `deferred` 状态不得冻结或重置这个时长。

活动休息跳过、立即跳过、休息不足时跳过、菜单跳过、推迟后跳过和逃脱都保留原起点。多次连续跳过仍保留最初的起点。桥接程序继续使用原有 45 分钟首次到期、超时 2 / 5 / 10 分钟逐级升级，以及固件 high-water mark，不把灯光等级或升级策略移入 StandLock。

StandLock 结算为完成的休息会结束旧连续工作段，下一次普通工作发布新起点。`null` 表示当前没有可报告的活动连续工作段。固定工作窗口外、普通计划停止或 Pomodoro 会话期间，不沿用旧起点。读取器仍按原有 rest / clear 规则处理真正完成的休息。

## 读取流程

1. **启动即读。** 每次打开当前路径读完整 JSON，再关闭文件。StandLock 原子替换快照，读取器应在刷新时重新打开路径。使用文件监听时，监听父目录能覆盖替换事件。
2. **校验后显示。** 校验版本、状态枚举、时间戳和字段类型。文件缺失、读取失败、版本未知、数据无效或过期时，清除由 StandLock 驱动的提示，恢复键盘项目的默认显示。字段为 `null` 时只清除对应的倒计时或活动读数。
3. **通知加轮询。** 分布式通知没有载荷，收到后重读。计划、提醒时间、推迟次数或连续工作段起点变化时会发通知，StandLock 正常移除快照时也会发。正常运行约每 5 秒刷新输入秒数和 `updatedAt`，桥接程序每 2–5 秒补读一次。这也能检测未收到通知时的过期和恢复。
4. **分别更新显示。** 计划提示由 `planState` 驱动，倒计时由 `nextBreakAt` 驱动，电脑活跃由 `inputIdleSeconds` 驱动。以 `postponed` 加未来时间为例，可以同时显示「已推迟」和距重现的倒计时。
5. **同步升级。** 只支持 v1 且拒绝未知版本的读取器会丢弃 v2 快照。StandLock 与 v2 读取器必须同步发布、同步验收。不支持版本和过期状态继续执行清除提示，不得把 v2 当作 v1 解析。

## MBR 联调验收

1. 在 MBR 用运行桥接程序的账户读一次文件，记录版本、计划状态、剩余时间和快照年龄。等待下一轮刷新，确认 `updatedAt` 增加，读取器持续可用。
2. 使用键盘并观察输入空闲值回落。等待一次休息，核对键盘跟随 `work → break`。连续推迟同一次休息两次，核对每次 `break → postponed → break` 的次数分别为 1 和 2，本轮结束后归零。确认推迟期间输入活动可独立变化。
3. 用一份离线快照测试 `nextBreakAt: null`、`inputIdleSeconds: null`、过期时间和不支持的版本。实际联调时，退出试用版或关闭开关，应看到文件消失且键盘回到默认显示。重新开启或启动后，应自动恢复。
4. 回报桥接程序的读取者、所用路径、观察到的转换与键盘实际效果。以实际键盘输出为整条链路的验收证据。
5. 工作超过 45 分钟后，分别跳过全屏休息、休息不足时跳过和连续跳过，确认 `continuousWorkStartedAt` 不变，底部坐站提醒不消失，原有 2 / 5 / 10 分钟升级继续。完成一次休息后，确认下一次普通工作发布新起点。另测 `inactive` 和 Pomodoro 会话，确认字段为 `null` 且不残留旧提醒。此项需要 v2 StandLock 与 v2 读取器共同验收。

参见[接口规格](../specs/standlock-local-status.md)、[StandLock Fork #1](https://github.com/ren2019/standlock/issues/1#issuecomment-7005827224) 和[多次推迟 #8](https://github.com/ren2019/standlock/issues/8)。
