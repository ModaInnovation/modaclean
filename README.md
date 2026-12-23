# modaClean

找出 AI Agent 留在 Mac 上的临时副本、工作树、构建产物和包缓存，说清每一项删了会不会丢东西、真正能腾出多少空间。

开发中，还没有正式发布。

## 清理时会发生什么

- 每一项动手前都重新检查，和扫描时对不上就跳过，并说明原因。
- 能重新生成的直接删除，其余移到废纸篓。
- 有未保存内容的先打包，解开逐字节核对一致后才移走，备份在 `~/Library/Application Support/modaClean/Rescued`，双击就能解开。
- 移到废纸篓的和保全过的，都能从「清理记录」放回原处。

不能重新生成的内容不会被直接删除。新增规则时，先在 `Tests/CleanCoreTests/CleanerTests.swift` 写出不该删的场景。

## 试用

    ./preview.sh ~/Applications    # 打出可以直接双击的 modaClean.app

| 按键 | 作用 |
|---|---|
| ↑ ↓ | 移动 |
| 空格 | 选中或取消 |
| 回车 | 在访达中显示 |
| ⌘A | 全选或全不选本页 |
| ⌘1～⌘6 | 总览、四种结论和清理记录 |
| ⌘F／⌘R | 筛选／重新扫描 |

## 扫描

    swift run -c release modaClean scan          # 汇总
    swift run -c release modaClean scan --json   # 完整结果
    swift run -c release modaClean scan --all    # 包括桌面、文稿和下载，系统会弹出授权

不用选目录。默认跳过媒体库、系统数据和云端文件，不联网，不读取对话内容。

## 四种结论

| 结论 | 含义 |
|---|---|
| `safe` | 能重新生成，或内容都已在远端 |
| `review` | 有 Git 无法作证的文件，需要用户判断 |
| `keep` | 有未提交、未推送的内容，或读不出仓库状态 |
| `inUse` | 有进程正在使用 |

说不清就不算可清理。规则集中在 `Sources/CleanCore/Judge.swift`。

## 可释放量

访达和 `du` 会把 APFS 克隆、硬链接重复计算。这里按克隆编号和引用数计算：共享数据只有在所有副本都删除时才计入。

## 界面配色

颜色只表达「该怎么处理」，类型靠图标区分。实心表示会被清理，浅色表示先留着。改动配色后须重新校验色觉差异和文字对比度。

## 测试

    swift test --parallel

用本机真实数据导出界面截图并计时：

    MODACLEAN_RENDER=/tmp/shots swift test --filter testRenderPages
