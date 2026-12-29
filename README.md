# LivePhotoImporter
Creat live photo with imported photos and paired vidoes from computer
# 实况导入助手 v1.2.0 更新包（方案 3：双向 Wi-Fi 传输 + 无压缩打包 ZIP）

本次仅更新 `Sources/` 目录下的 5 个文件，**不需要**改动你已经配置好的 `AppIcon.png`、`project.yml` 和手动触发版 `.github/workflows/build.yml`！

## 包含文件（全部上传到仓库的 `Sources/` 文件夹内）
- `Info.plist`：新增 `NSPhotoLibraryUsageDescription`（读取系统相册实况原片所需权限说明），保留所有全屏与本地网络配置。
- `LivePhotoEngine.swift`：新增系统相册实况原片双文件提取（`.HEIC`/`.JPG` + 同名 `.MOV`）与“文件”App 普通文件拷贝到独立 `WiFiOutbox` 待导出区，并彻底隔离接收箱与待导出区的扫描和清理。
- `PureZipWriter.swift`（新增）：纯 Swift 零依赖无压缩（STORE）流式 ZIP 打包器，支持中文 UTF-8 文件名与 >4GB ZIP64，直接边读边发给电脑浏览器，**不额外占用 iPhone 临时磁盘空间**。
- `WiFiUploadServer.swift`：升级为双向传输服务，同一网页内包含「上传到手机」和「导出到电脑」两个标签页，支持单文件流式下载与一键打包 `.zip` 下载。
- `ContentView.swift`：整合顶部双向 Wi-Fi 开关、电脑→手机导入区（新增已配对文件名展开查看）、手机→电脑导出区（支持相册实况原片与普通文件），同时清理掉了之前“方式 A / 方式 B”的违和标题。

## 三项优化内容
1. **电脑 → 手机支持任意格式 + 可选实况合成模式**：默认放开所有文件格式（PDF、文档、音频、压缩包、图片、视频等）；手机端新增「实况照片合成模式（仅图片与 MOV）」开关，开启后手机展开配对与合成区域，电脑网页端也会自动同步切换为仅筛选上传图片与 MOV（网页端也可手动勾选过滤）。
2. **修复确认框飘到屏幕顶部**：将两个 `.confirmationDialog` 分别直接绑定到对应的清空按钮上，弹窗会紧贴着所点击的按钮上方弹出。
3. **修复“清空本机接收箱”不随空状态变黑/无反馈**：新增实时统计本机接收箱文件数并在返回前台或收到文件后自动刷新；有文件时呈红色可点击，清空（或为 0 个文件）后与“清空待导出区”完全一致自动变黑禁用，并在清理区下方直接显示已删除文件数。
