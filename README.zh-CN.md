<h1 align="center">
  <img src="Resources/modaClean.png" width="80" alt=""><br>
  modaClean
</h1>

<p align="center">
  <strong>清理 AI Agent 留在 Mac 上的东西</strong><br>
  找出临时副本、工作树、依赖和缓存，说清删了会不会丢东西<br>
  Apple 芯片 · macOS 15 或更高版本 · 免费开源
</p>

<p align="center">
  <a href="https://modainnovation.com/modaclean/download"><strong>下载 Mac 版</strong></a> ·
  <a href="https://modainnovation.com/modaclean/zh">官网</a> ·
  <a href="README.md" lang="en">English</a>
</p>

modaClean 是面向开发者的免费开源 **CleanMyMac 平替**，专门清理 AI Agent 和构建工具留下的东西，不查杀恶意软件。它属于 Moda 系列，一套免费开源的 [Setapp 平替](https://github.com/ModaInnovation)。

打开就扫，不用选目录。每一项都写明依据，由你决定清不清。

## 功能

- **总览**：面积图画出每一项能腾出多少，点一块就能看到它是什么。
- **四种结论**：可以清理、需要确认、有未保存内容、正在使用。
- **先保全，再清理**：有未提交或未推送的内容时，先打包并核对备份，再移走原文件夹。
- **清理记录**：移到废纸篓的和保全过的，都能放回原处。
- **大目录**：从大到小列出个人目录和「应用程序」里最占空间的文件夹，只看不删。
- **应用**：把每个应用的本体、缓存和数据加在一起算，可以清理缓存，也可以卸载。
- **卸载**：应用和关联文件一起移到废纸篓，移走哪些由你勾选，可以从「清理记录」一起放回。
- **真实大小**：多处共享的数据只在全部删除时才计入，不会报出删完也腾不出来的数字。

默认不检查桌面、文稿和下载，需要时可以打开。扫描不读取文件内容和对话正文。应用只在检查更新时联网，可以在「更新」里关闭。

## 清理时会发生什么

- 每一项动手前都重新检查，和扫描时对不上就跳过，并说明原因。
- 能重新生成的直接删除，其余移到废纸篓。
- 有未保存内容的先打包，解开逐字节核对一致后才移走。备份在 `~/Library/Application Support/modaClean/Rescued`，双击就能解开。

## 安装

1. [下载最新 DMG](https://modainnovation.com/modaclean/download)，打开后把 **modaClean** 拖入「应用程序」。
2. 从「应用程序」启动。如果系统拦截首次启动，请到「系统设置 → 隐私与安全性」选择「仍要打开」。

## 已知限制

- 判断有没有未保存的内容需要 Git。没装 Git 时，所有仓库都会留着不动。
- 一个仓库借用另一个仓库的数据时，只有两个都在扫描范围内才看得出来。
- 保全工作树会在原仓库留下一条锁住的记录，放回时解锁。

## 按键

| 按键 | 作用 |
|---|---|
| ↑ ↓ | 移动 |
| 空格 | 选中或取消 |
| 回车 | 在访达中显示 |
| ⌘A | 全选或全不选本页 |
| ⌘1～⌘8 | 切换页面 |
| ⌘F／⌘R | 筛选／重新扫描 |

## 本机构建

需要 Xcode 26.3 或更新版本。

    bash Tests/run.sh
    ./setup-signing.sh
    ./build.sh

只扫描、不打开界面：

    swift run -c release modaClean scan [--json] [--all]

检查界面时可以导出全部页面的截图：

    MODACLEAN_RENDER=/tmp/shots swift test --filter testRenderPages

调试版设置 `MODACLEAN_SANDBOX=<目录>` 后，扫描和清理只在该目录的 `home` 和 `tmp` 里进行。

规则集中在 `Sources/CleanCore/Judge.swift`，说不清就不算可清理。改动规则时，先在 `Tests/CleanCoreTests` 写出不该删的场景。界面颜色只表达「该怎么处理」，改动后须重新校验色觉差异和文字对比度。

## 许可证

Apache License 2.0

文中提到的其他产品名称是各自所有者的商标，与 Moda Innovation 没有关联。
