# 收盘后归档任务的推送重试配置

## 背景

每日归档由平台层 automation 触发（收盘后 15:10 之后）。沙箱内没有 cron、调度配置不可读，
因此平台定时配置需在平台侧修改；本仓库只负责提供可可靠调用的推送入口。

脚本 `scripts/push_with_retry.sh` 已入库，定时任务每次运行 clone/pull 后都能拿到，
不会因沙箱重建而丢失。

## 定时任务里「Git 步骤」应替换为

归档脚本写完当天 4 个 data 文件之后，**不要再直接执行 `git commit` / `git push`**，
改为调用本脚本（脚本会自动判断当天数据是否已提交，未提交则只提交这 4 个文件，然后推送）：

```bash
cd /workspace/intraday_basis_save
bash scripts/push_with_retry.sh main "$(TZ=Asia/Shanghai date +%F)"
```

第二个参数是会话日（Asia/Shanghai 今天）。可选显式写死，例如 `2026-12-21`。

## 重试模式

脚本默认「常驻循环」：推送失败后每 30 分钟重试一次，直到确认远端包含目标提交才退出。

| 场景 | 调用方式 | 重试由谁驱动 |
|---|---|---|
| 单次运行可常驻（推荐） | 默认（不加环境变量） | 脚本内部 `sleep` 循环 |
| 平台会杀掉单次运行进程 | `PUSH_ONCE=1 bash scripts/push_with_retry.sh main <日期>` | 平台「失败后 N 分钟重试」 |

可调环境变量：

- `RETRY_INTERVAL`：循环模式重试间隔秒数，默认 `1800`（30 分钟）。
- `RETRY_LOG`：日志路径，默认 `/tmp/push_retry_intraday_basis_save.log`。
- `PUSH_ONCE=1`：单次模式，成功 `exit 0`、失败 `exit 1`，不内部等待。

## 脚本保证

- 幂等：远端已含目标提交则秒退，不重复推送。
- 每轮重新获取令牌（应对过期），只经变量引用，绝不打印。
- 先试 `x-access-token`（实测可用），失败回退 `oauth2`；对 502 做 0/5/10 秒短重试。
- 日志全程脱敏；成功或被中断（SIGTERM/CTRL-C）都把 remote 恢复为无凭据 URL，令牌不残留。
- 禁止交互式凭据输入，避免无人值守时卡死。

## 前提假设

重试能跨运行生效的前提是：失败当天的 data 文件与本地提交保留在同一个 workspace 中
（本环境 workspace 跨运行持久）。若平台每次都全新 clone 且丢弃 workspace，则必须由
平台侧在失败后 30 分钟重新触发「先补推」逻辑，否则新 clone 里没有当天未推送的数据。
