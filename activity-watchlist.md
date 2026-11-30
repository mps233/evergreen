# 明日方舟活动监测源

> **历史文件（2026-11-27 迁移前）**：当前活动源由 profile 与机器本地 `appendPrompt` 提供；本文件仅作资料参考。

这是独立于依赖巡检的活动监测线。**只读 + 只出报告**，不改代码、不触发 MAA/ADB/scrcpy。

## 固定关注

| 源 | repo / 分支 | 看什么 | 信号 |
| --- | --- | --- | --- |
| MaaCore | `MaaAssistantArknights/MaaAssistantArknights` / `dev-v2` | `resource/tasks/tasks.json`、`resource/tasks/Stages/*.json`、`resource/global/*` | 新活动导航链 `<CODE>-OpenOpt` / `<CODE>-Open`、新 stage task |
| MaaResource | `MaaAssistantArknights/MaaResource` / `main` | `resource/Arknights-Tile-Pos`、`resource/tasks/hotfix`、`resource/template` | 新活动地图、OCR 热修、模板 |
| GameData | `Kengxxiao/ArknightsGameData` / `master` | `zh_CN/gamedata/excel/activity_table.json`、`stage_table.json`、`zone_table.json`、`item_table.json` | 新活动、关卡、区域、物品 |
| 官方/PRTS（可选） | `ak.hypergryph.com`、`prts.wiki` | 活动公告、活动页 | 公告标题、活动时间、新机制 |

## La Pluma 的适配基准

活动运行链路在 `go/internal/app/activity/`，关键判定：

- `navigation.go` 的 `AssessActivityNavigation` 要求：
  - 活动 code 匹配 `^[A-Z0-9]{2,8}$`
  - 存在 `<CODE>-OpenOpt`
  - 存在 `<CODE>-Open` 或 `<CODE>-OpenOcr`
  - 至少一个 stage task 的 `sub` 引用 `<CODE>-OpenOpt`，且 `next` 非空
  - stage 后缀只认 `-N`、`-EX-N`、`-S-N`、`-MO-N`、`-TR-N`
- `current.go` 从 `StageActivityV2` / `maa activity` / PRTS 解析活动 code 和名称，code 模式是 `[A-Z]{2,3}`。
- `gamedata/seed.go` 使用 `stage_table.json`、`zone_table.json`、`item_table.json`、`character_table.json`、`skill_table.json`、`handbook_info_table.json`。
- `discovery.go` / `prts.go` 按 stage code 查 PRTS 作业；新 stage 是否有作业会影响可执行性。
- `docs/maa.md` 记录 MAA 任务参数与 `OperProgress` 的约束。

## 判定规则

1. **先看导航链是否完整**：没有 `<CODE>-OpenOpt` / `<CODE>-Open` 或 stage task 不引用它 → 需要适配。
2. **再看 code / 后缀**：混合大小写（例如 `AveMujica`）或新后缀（例如 `-SR-`、`-RA-`）→ 需要适配。
3. **再看数据源**：GameData 新 stage/zone/item 出现，但 MaaCore 还没有对应 task → 观察，等 MaaCore 跟进。
4. **再看类型**：新活动 type（例如 `RA`、`Roguelike`、`ClimbTower`）如果现有 activity 流程不支持 → 需要适配或观察。
5. **首轮只建基线**：把当前 HEAD、当前活动 stage code 存进 `activity-state.json`，不把历史活动当新发现。
6. 报告只写证据和结论；不改代码；需要动作的条目用 `| activity-review |` 标记。
