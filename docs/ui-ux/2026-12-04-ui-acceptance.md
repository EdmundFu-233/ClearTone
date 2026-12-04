# 澄音三端 UI 验收记录

基线为 `2db0604`，应用版本为 27.1.1。本轮实际运行环境为 macOS 27.2.1（26B131）、Xcode 27.2（27B52）和 Qt 6.12.1。按用户确认的范围，本轮在 Mac 原生窗口与 Qt 离屏环境采证，Windows 虚拟机和 iPhone 留给用户后续实测。本机具备 iOS Simulator SDK，未安装模拟器运行时，iPad 也待实机验收。

## A–I 实现与验证

| 工作包 | 已实现或保留的入口 | 本轮证据与验证边界 |
|---|---|---|
| A · 队列 | 桌面播放器 → 队列。Mac 和 Qt 均显示一处数量与关闭，空队列禁用清空。标准确认框显示条数和停播后果，取消为默认动作。按队列项 ID 播放、移除和移动，保留重复曲目与 Mac 拖放。iOS 保留原有确认和编辑模式。 [Mac 队列](../../ClearTone/Features/NowPlaying/QueuePanelView.swift) · [Qt 队列](../../windows/src/ClearTone/Features/NowPlaying/QueuePanelView.cpp) · [iOS 队列](../../ClearToneiOS/IOSNowPlayingView.swift) | Mac 原生窗口显示三首合成曲目，当前曲和每个移除按钮可从辅助功能树读取，标准确认框已打开。Qt 验证空、单首、三首含重复项和 120 首；Return 或 Esc 取消，保留队列顺序、当前项、播放状态及测试夹具的进度；确认产生一次队列变更。连续出声播放、Mac 模态默认键及焦点返回待实测。 [Qt 布局用例](../../windows/tests/tst_gui_layout.cpp) |
| B · Qt 选中、键盘与读屏 | 选中色共享 `QPalette::Highlight` 和 `HighlightedText`，增加选中标记和焦点轮廓。歌曲和队列有可导出名称、状态，卡片提供可激活动作。Qt 列表调度 Enter、双击、菜单键和 Shift+F10；全局快捷键让出文本输入和按钮操作。Windows 接入成对系统高对比度色与主题变化通知。 [主题](../../windows/src/ClearTone/DesignSystem/CTTheme.cpp) · [绘制](../../windows/src/ClearTone/DesignSystem/SmoothNavigationDelegate.cpp) · [共享控件](../../windows/src/ClearTone/Features/Shared/UIComponents.cpp) | Qt 离屏截图和像素断言验证选中底色、标记与焦点，`QAccessible` 读取行名与卡片动作。原生 Windows Narrator/UIA、中文输入法、系统对比度实时切换和所有窗口交互态待测。 |
| C · Mac 播放动作 | 发现推荐常驻播放按钮，队列常驻移除。电台分类使用 Button，电台详情可返回，节目播放与纯图标播放器操作有语义名称。主播放栏与迷你播放器提供相应状态。 [发现](../../ClearTone/Features/Discover/DiscoverView.swift) · [电台](../../ClearTone/Features/Radio/RadioView.swift) · [播放栏](../../ClearTone/App/PlayerBarView.swift) · [迷你播放器](../../ClearTone/App/MiniPlayerView.swift) | 队列语义和视觉已看见。原生界面工具绑定测试窗口超时，未完成连续键盘路径和 VoiceOver 实测。 |
| D · Mac 顶栏与头像 | 保留原生侧栏开关，收紧顶部搜索和账号行。⌘F 区分当前可见的搜索输入，搜索会话跨导航保留。头像把显示点数与缓存像素分开，账号切换取消旧请求。960 pt 内容宽的队列为 250 pt，上限 320 pt。 [主窗口](../../ClearTone/App/MainWindow.swift) · [头像](../../ClearTone/DesignSystem/CoverImage.swift) | 同条件顶栏与队列前后图。合成头像回归验证 40 pt 烘焙、80 像素中间结果及缓存显示尺寸可独立调整。登录头像加载前后四态、⌘F、常用窗与宽窗两侧面板组合待测。 [位图用例](../../Tests/CoverImageThreadSafetyTests.swift) |
| E · 局部失败和重试 | Mac 搜索四类共用分页尾部，失败后显式重试已提交查询的同一页。推荐、每日歌曲与榜单各自恢复。Mac 本地导入重试同类文件或文件夹选择器。桌面喜欢、我的歌单和评论能保留可用结果，并按账号身份隔离。Qt 私有缓存读取要求已校验账号，旧版无归属的单份缓存由首次成功拉取补上归属。 [Mac 搜索](../../ClearTone/Features/Search/SearchView.swift) · [推荐状态](../../ClearTone/Core/Discover/RecommendationSection.swift) · [本地导入](../../ClearTone/Features/Library/LocalMusicView.swift) · [Qt 账号状态](../../windows/src/ClearTone/App/AppState.cpp) | XCTest 覆盖四类分页、失败保留、换号丢弃晚到响应与推荐重试，Qt 测试覆盖账号隔离及旧数据。真实网络错误、无权限、冷却和重新登录仍需按平台确认实际提示。 |
| F · iPhone 发现和播放 | 公开歌单、明确登录入口和精简榜单优先。登录后有每日歌曲和完整榜单路由。完整播放器集中队列入口，播放主控与迷你栏按钮有独立命中区，上一首可用状态考虑回到开头。 [移动发现](../../ClearToneiOS/IOSBrowseViews.swift) · [移动播放器](../../ClearToneiOS/IOSNowPlayingView.swift) · [迷你栏](../../ClearToneiOS/IOSRootView.swift) | Simulator SDK 构建通过。小屏首屏能看到的条目数、横屏、实际触控、播放和失败状态待 iPhone。 |
| G · Qt 窗口 | 采用系统窗口框架。在宽窗显示带文字侧栏，650–819 逻辑像素使用导航栏并保留菜单，低于 650 通过菜单导航。全局搜索分标签和键帽，播放栏次要操作集中在更多，窄窗保留主要播放操作。 [主窗口](../../windows/src/ClearTone/MainWindow.cpp) · [搜索](../../windows/src/ClearTone/Features/Search/SearchView.cpp) | Qt 离屏覆盖 500、640、720、900、1200 和 1440 × 560，包含 500 宽时的 1.5× Qt 字号，断言当前页和搜索草稿保留、控件在界内。Windows Snap、Alt+Space、Win+Z、跨显示器缩放和托盘仍需原生环境。 |
| H · iPad、大字和 Widget | iOS 18+ 采用可转侧栏的原生标签导航，iOS 17 延用四个标签。搜索会话放在根视图，明确打开 Widget 目的地时只重置目标标签的栈。拥挤的搜索、评论和登录选项在辅助字号使用菜单。小 Widget 整体进入发现，中、大使用五个独立链接。 [移动根导航](../../ClearToneiOS/IOSRootView.swift) · [Widget](../../ClearToneiOSWidget/ClearToneWidget.swift) | Simulator SDK 构建了应用和 Widget，包检查通过。XCTest 覆盖 URL 解析。iPad 连续调整宽度、最高辅助字号和逐个 Widget 实际点击待测。 |
| I · 既有页面 | 共享歌曲行、导航、面板、搜索和错误反馈覆盖多页。下表记录各平台入口及覆盖范围。 | Mac 原生采样和 Qt 离屏界面覆盖范围见下。移动页面本轮为源码与构建证据。 |

## 既有页面覆盖

| 页面组 | Mac 与 Qt | iPhone / iPad |
|---|---|---|
| 发现、每日推荐、榜单、私人 FM、电台 | Mac 发现推荐有分区反馈，电台分类可用键盘访问，节目有明确播放动作。Qt 保留“每日推荐歌单”，测试覆盖发现、榜单、电台和私人 FM 页面及现有栏目约定。 | 发现、公开推荐歌单、每日歌曲、精简榜单和完整榜单路由。私人 FM 和电台目录在现有移动路由中不适用。 |
| 搜索、热搜、联想、四种结果 | 共用已提交查询／草稿分离策略，分页错误保留结果。Qt 验证草稿随主题和调宽保留、输入内全选退格、联想高度。原生中文 IME 和建议选择路径待测。 | 保留四类筛选和分页，辅助字号筛选使用含当前值的菜单。键盘与底部安全区待测。 |
| 资料库、喜欢、本地、最近、我的歌单 | 喜欢和用户歌单显示加载错误及重试；Mac 本地重开对应选择器，Qt 离屏打开这些页面。账号失效和缓存隔离有自动化。联网创建、重命名和改歌单待测。 | 资料库保留喜欢、最近、本地文件导入、用户歌单和写操作。大字和联网操作待测。 |
| 歌单、专辑、歌手、榜单详情 | 保留既有详情与四种播放操作语义。Qt 离屏测详情头在 560、720、1000 宽时为曲目留空间，测长歌名与艺人全称的无障碍导出。Mac 详情键盘路径待测。 | 复用现有集合详情和歌曲行动作，长歌名在辅助字号可换行。详情滚动和横竖屏待测。 |
| 正在播放、歌词、队列、迷你窗口、菜单栏／托盘 | 队列操作见 A，Qt 验证播放器滑杆在界内、托盘菜单文字绘制和关闭快捷键逻辑。Qt 隐藏、减少动态效果或系统高对比度时停环境动画。Mac、Qt 的播放恢复、歌词和来源状态有自动化，真机媒体键、菜单栏与托盘生命周期待测。 | 保留局部进度、系统音量/AirPlay、歌词手动浏览和睡眠定时。桌面迷你窗、菜单栏和托盘不适用。 |
| 评论、消息／私信、个人资料、登录 | 评论刷新失败保留数据，取消和切换使旧请求作废。Qt 离屏打开消息、资料和登录面板。验证码／二维码过期、账号失效、限流和读屏顺序待实测。 | 评论、登录及相应辅助字号布局已编译；独立消息／私信和个人资料页面在现有移动路由中不适用。 |
| 设置 | 保留原有选项及平台入口，Qt 离屏打开设置，Mac 菜单和 Qt 托盘进入设置待实测。 | 保留设置标签，账号状态与行布局适配辅助字号，实机返回路径待测。 |

## macOS 原生窗口证据

基线与改后分别运行独立的 27.1.1 Debug 应用，使用隔离持久化、访客、深色、系统默认字号、原生 Retina 2×。窗口外框为 960 × 692 pt，含 52 pt 标题栏，内容为 960 × 640 pt。队列预载三首合成曲目，两项同曲且条目 ID 不同，处于暂停状态。图为原生窗口截图的局部裁切。顶栏对照为访客账号占位图，已登录头像几何的证据来自合成位图测试。

| 检查 | 改前 | 改后 |
|---|---|---|
| 顶栏 | [搜索与账户](evidence-2026-12-04-acceptance/mac-toolbar-before.png) | [收紧后的同一行](evidence-2026-12-04-acceptance/mac-toolbar-after.png) |
| 队列 | [320 pt 面板，清空为垃圾桶](evidence-2026-12-04-acceptance/mac-queue-before.png) | [250 pt 面板，独立清空与关闭，逐项移除始终可见](evidence-2026-12-04-acceptance/mac-queue-after.png) |

改后辅助功能树读到 `3 首`、`当前曲目`、`关闭队列`、`清空队列` 和按歌名区分的移除按钮。打开清空后，系统呈现“清空播放队列？”、“将移除队列中的 3 首歌曲，并停止播放。”和“取消”“清空队列”。这次窗口采样证实对话框及名称出现，实际键盘默认按钮与面板关闭后的焦点还需确认。

## Windows Qt 离屏证据

同为 macOS Qt 6.12.1 Fusion 离屏渲染，27.1.1，默认字号、1×，使用隔离的访客数据和合成曲目。导航图裁切自 900 × 560 的搜索页，播放栏位于裁切区域之外。改后展示键盘焦点。空队列前后为 900 × 560、深色、私人 FM、未播放。紧凑队列为 500 × 560、浅色、三首合成测试曲目，当前项已选择，音频未出声。

| 检查 | 改前 | 改后 |
|---|---|---|
| 浅色导航 | [选中搜索](evidence-2026-12-04-acceptance/qt-navigation-light-before.png) · `#FFFFFF` / `#FBECE8` · **1.15∶1** | [选中标记和焦点](evidence-2026-12-04-acceptance/qt-navigation-light-after.png) · `#B83F36` / `#FBECE8` · **4.80∶1** |
| 深色导航 | [选中搜索](evidence-2026-12-04-acceptance/qt-navigation-dark-before.png) · `#10141C` / `#3B2B30` · **1.38∶1** | [选中标记和焦点](evidence-2026-12-04-acceptance/qt-navigation-dark-after.png) · `#F58B7B` / `#3B2B30` · **5.63∶1** |
| 空队列 | [两个关闭控件](evidence-2026-12-04-acceptance/qt-queue-900-before.png) | [一个关闭控件、清空禁用](evidence-2026-12-04-acceptance/qt-queue-900-after.png) |
| 宽度 500 逻辑像素 | 基线窗口最小宽度为 900 逻辑像素 | [导航菜单、联想、更多](evidence-2026-12-04-acceptance/qt-search-500.png) · [三首队列](evidence-2026-12-04-acceptance/qt-queue-500.png) · [清空确认](evidence-2026-12-04-acceptance/qt-queue-confirm-500.png) |

改后对比度按绘制配色的 sRGB 相对亮度计算。回归通过窗口抓图校验选中背景、标记和可见焦点的实色像素。系统高对比度及非激活、悬停、禁用各态的实际屏幕读数仍需 Windows 采证。

## iPhone、iPad 与 Widget 前后证据

本轮移动端保留源码对照和构建结果。无需设备即可用 `git diff 2db0604 -- ClearToneiOS ClearToneiOSWidget` 核对改动；可用运行环境中没有移动界面截图。

| 平台 | 改前 | 改后 |
|---|---|---|
| iPhone | 发现首卡有三行宣传文案，播放器两处队列按钮 | 首屏从音乐入口开始，公开内容可直接浏览，完整播放器固定一处队列。 [发现](../../ClearToneiOS/IOSBrowseViews.swift) · [播放器](../../ClearToneiOS/IOSNowPlayingView.swift) |
| iPad | 浏览和资料库沿用固定四标签样式 | iOS 18+ 使用系统可转侧栏标签，搜索草稿和每个导航栈按既有语义维持，iOS 17 回退保留四个标签。 [导航](../../ClearToneiOS/IOSRootView.swift) |
| Widget | 多尺寸布局使用较多装饰和重复信息 | 小尺寸显示发现，中、大尺寸分别布局五个带名称的动作。 [Widget](../../ClearToneiOSWidget/ClearToneWidget.swift) |

## 构建与回归

| 检查 | 命令与结果 |
|---|---|
| macOS 构建 | `xcodegen generate` 后按 target 构建，`xcodebuild -project ClearTone.xcodeproj -target ClearTone -configuration Debug build CODE_SIGNING_ALLOWED=NO` 通过。 |
| macOS 回归 | `./scripts/run-tests.sh` 执行 **632 项，0 失败**。走仓库的 App → Tests 编译顺序和隔离存储。 |
| iOS/iPadOS 与 Widget 构建 | `./scripts/build-ios.sh --simulator` 通过。应用和 Widget 打包，entitlement 检查为空，唯一扩展为 Widget，后台模式仅 `audio`，包内无 Node。没有安装或执行 Simulator App。 |
| Windows Qt 源码在 Mac 构建 | `cmake -S windows -B windows/build-dev -DCMAKE_PREFIX_PATH="$(brew --prefix qt)" -DCT_BUILD_TESTS=ON` 与 `cmake --build windows/build-dev -j8` 通过。Rust helper 以 `cargo build --locked --offline --release --manifest-path windows/helper/Cargo.toml` 单独构建通过。 |
| Windows Qt 离屏回归 | `TMPDIR="$(realpath "$TMPDIR")" ./windows/scripts/run-tests.sh windows/build-dev` 执行 **28 个 CTest 目标，0 失败**。Qt Test 汇总为 345 项通过（含初始化与清理），14 项按平台或音频后端跳过。其中带截图的 `tst_gui_layout` 为 **17 项通过，0 失败**。最初未规范化的 `/var/folders` 临时路径使未修改的 `tst_storage_paths` 遇到 `/private/var/folders` 比较差异，规范化进程环境后通过。 |
| Windows GitHub 回归条件 | GitHub runner 的原生桌面将 1440 宽的测试窗限制在 1028。原生用例按当前屏幕可容纳的宽度执行，离屏仍覆盖全组尺寸。CTest 为 GUI 用例保留首次运行的断言报告。 |
| Windows Qt 启动冒烟 | `QT_QPA_PLATFORM=offscreen ./windows/build-dev/ClearTone --smoke-test 20` 配合隔离存储和本机 Rust helper，记录 helper 启动后正常停止。 |

本地原始输出位于 `build/ui-acceptance/`，截图样本随本文保留。最终 `git diff --check` 通过。

## 后续实机复测

| 平台 | 路径与通过条件 |
|---|---|
| Mac | 不移动鼠标，从推荐或 ⌘F 搜索播放一首歌，打开队列后用键盘移除非当前项，再返回原按钮。播放进行中打开清空，分别用 Return、Esc、取消按钮复测条目 ID、当前曲、播放意图和连续进度。再确认清空只停一次。VoiceOver 核对曲目、独立歌手链接和按钮名称。960 × 640、常用窗、宽窗各测侧栏与队列；登录头像跑未载入、远程载入、缓存和回退四态，补测 ⌘1…⌘0、菜单栏、迷你窗。 |
| Windows 11 | 复跑找歌 → 回车播放一次 → 队列 → Esc → 返回触发控件。以 Narrator/UIA 检查歌曲、卡片、当前曲及菜单，中文 IME 组合期间发送常用快捷键。检查 Snap 悬停、Win+Z、Alt+Space、最小化／恢复、托盘和媒体键。500／640／900／1200 有效宽度下试 100／150／200% 及混合 DPI，切换系统对比度、字号、减少动态效果后观察既有窗口。 |
| iPhone | 访客发现 → 公开歌单 → 单曲 → 迷你栏 → 完整播放器 → 队列 → 返回详情。小屏、常规宽度和横屏检查首屏入口，默认字号和最大辅助字号检查按钮命中、键盘出现后的末行和安全区。用长歌名、无封面、缓冲／失败、纯音乐、缓存和睡眠定时复测。 |
| iPad | 从资料库或搜索进入详情，旋转、缩到窄分屏再展开，确认选中项、搜索草稿、播放和返回路径保留。补测硬件键盘、最大辅助字号、iOS 17 回退及键盘弹出后的末行。 |
| Widget | 主屏小／中／大分别检查浅色、深色、系统着色和可移除背景条件。依次验证五个目的地的冷启动、后台恢复、目标标签已经有深层详情和空队列；小尺寸整块只打开“发现”。 |

本轮 Qt 离屏已通过列表键盘激活、精确移除、取消与焦点回收测试。Mac 已取得界面和辅助功能树证据，完整键盘链路、播放中取消和登录头像仍待复测。最窄 Qt 画面及其增大字号测试已通过，Mac 最窄内容宽度已采样，移动端实际大字布局待设备验证。
