# 工作与休息统计原型

这个分支保存设计评审中使用的网页原型和 SwiftUI 预览。页面使用同一组示例日期和数字。

- [网页原型](browser.html)可在本地浏览器打开。打开后切换日、周、月，或在地址末尾加 `?demo=legacy` 查看只有历史估算的三天空白钟点轴。
- [原生预览](../../StandLock/Views/Settings/Pages/StatisticsPrototypeView.swift)嵌入 StandLock 的设置窗口。宽窗并排显示周图和当天明细。窄窗把明细放在图下。
- [示例数据周视图](week.png)展示发生时刻、颜色图例和日期选择。[历史估算视图](legacy.png)展示没有区间历史时的页面。[月热力图](month.png)展示按时长着色的月格。

## 运行原生预览

签名设置按仓库的本地开发流程配置。生成项目后，带预览编译条件构建，并指定独立的 bundle identifier。

```sh
xcodegen generate
xcodebuild -project StandLock.xcodeproj -scheme StandLock -configuration Debug \
  -derivedDataPath /tmp/standlock-statistics-reference \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG STANDLOCK_STATISTICS_PROTOTYPE' \
  PRODUCT_BUNDLE_IDENTIFIER=com.yagizdokumaci.standlock.statistics-reference \
  CODE_SIGNING_ALLOWED=NO build
open /tmp/standlock-statistics-reference/Build/Products/Debug/StandLock.app
```
