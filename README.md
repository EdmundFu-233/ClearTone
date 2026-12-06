# 澄音 ClearTone

澄音是第三方网易云音乐播放器，可以播放在线歌曲和本地文件，并提供同步歌词和桌面播放控制。Apple 版使用 **SwiftUI** 构建界面，并通过 **AVFoundation** 播放音频。macOS 版使用 **Metal** 绘制动态背景。

项目提供 macOS 14 及以上、iOS/iPadOS 17 及以上和 Windows x64、ARM64 版本。macOS 的联网功能需要随包运行的 Node.js 辅助进程，仓库提供的辅助进程安装脚本面向 **Apple Silicon**。iPhone 和 iPad 版直接连接网易云服务，构建时可以跳过 Node.js 安装步骤。Windows 版使用 **Qt 6 Widgets 和 C++20**，并通过 Rust 辅助进程访问网易云服务。[iPhone 和 iPad 构建及免费账号签名](docs/ios/README.md) · [Windows 编译和打包](windows/README.md)

## 功能

macOS 版提供以下功能。iPhone 和 iPad 版的功能可在移动端开发说明中查看。[iOS 开发说明](docs/ios/README.md#已实现)

- **发现与搜索**提供每日推荐，支持按歌曲、专辑、歌手或歌单查询，并提供搜索联想和历史。侧栏提供榜单、私人 FM 和电台入口。
- 要查看**在线资料库**里喜欢的音乐或管理自己的歌单，可以先用二维码登录。澄音也提供专辑和歌手详情、个人资料、评论和消息页面。
- **本地音乐**可以导入文件或扫描文件夹，并读取歌名等信息来建立曲库索引。导入支持 MP3、M4A、AAC、WAV、FLAC、AIFF 和 ALAC 文件，文件采用 macOS 不支持的编码时就无法播放。
- **播放控制**包括队列、随机播放历史和音质选择。也可以通过系统媒体控制、菜单栏播放器或迷你播放器操作。
- **歌词与外观**支持显示 LRC 和 YRC 歌词、翻译及音译，并可调节歌词的显示时间。界面提供深浅两种主题和 Metal 动态背景。
- **音频缓存**采用目标码率为 128 kbps 的 Opus 编码。重播在线歌曲时，应用会优先使用已有的缓存。

## 开发环境

| 项目 | 要求 |
| --- | --- |
| 系统与硬件 | macOS 14.0+，Apple Silicon Mac |
| Xcode | 配备 Swift 6 工具链及可用 Metal 编译工具的完整 Xcode |
| Swift | 6.0+ |
| XcodeGen | 2.46+ |
| Node.js / npm | 安装辅助进程依赖时需要 `npm` |
| 签名 | 构建脚本使用本机的 Apple Development 证书及其所属团队 |

macOS 应用从自己的安装包启动 Node.js v22.23.4（ARM64）。只有准备构建环境时才需要单独安装 `npm`，因为辅助进程安装脚本会调用它来安装依赖。

## 从源码运行

以下命令均在仓库根目录执行。

### 1. 准备依赖

开发机缺少 XcodeGen 或 Node.js 时，可以通过 Homebrew 安装。Homebrew 的 Node.js 包提供 `npm`。

```bash
brew install xcodegen node
```

首次打开 Xcode 时，要按提示装完所需组件。可以用以下命令检查当前选中的工具链与已安装的工具版本。

```bash
xcodebuild -version
xcrun swift --version
xcodegen --version
npm --version
```

### 2. 安装辅助进程

```bash
./scripts/setup-helper.sh
```

首次准备环境时，脚本会下载 Node.js v22.23.4，并用 Node.js 发布站 `SHASUMS256.txt` 对应的 SHA-256 值校验压缩包。随后，脚本会运行 `npm ci --omit=dev --ignore-scripts`，按锁文件中的版本安装依赖。

- 克隆仓库时会一并取得 `ClearTone/Resources/HelperRuntime/api/`，其中包含基于 NeteaseCloudMusicApiEnhanced 4.40.1 的辅助进程代码。
- Git 不跟踪运行时文件 `bin/node` 和依赖目录 `api/node_modules/`。首次构建前须先用安装脚本准备这两项，否则发布构建会在检查依赖时中止。
- 安装脚本需要连接 Node.js 下载站和 npm 软件包仓库，以下载运行时和安装依赖。

### 3. 配置开发签名

要用本机证书构建 macOS 安装包，应把 `ClearTone` 和 `ClearToneTests` 构建目标的 `DEVELOPMENT_TEAM` 改成自己的团队 ID，并在系统钥匙串中安装该团队的 Apple Development 证书。团队 ID 不匹配时，构建脚本会在编译前停止。[project.yml](project.yml)

XcodeGen 每次都会按 `project.yml` 生成工程，所以要把长期使用的构建配置写入 `project.yml`。

### 4. 构建并打开应用

`build-app.sh` 会编译 Release 版，签名应用及包内的 Node.js，并试运行辅助进程。可以用 `--no-install` 将产物留在临时目录，再从该目录打开应用。

```bash
# 生成工程并构建 Release；暂不安装到 /Applications
./scripts/build-app.sh --no-install

# 打开构建产物
open /tmp/cleartone-stage/澄音.app
```

执行脚本时省略 `--no-install`，脚本就会把产物安装到 `/Applications/澄音.app`，并替换该位置已有的同名应用。

日常开发可以用 XcodeGen 生成工程并在 Xcode 中查看源码。

```bash
xcodegen generate
open ClearTone.xcodeproj
```

在终端编译 Debug 版时，应指定 `ClearTone` 构建目标。使用 `ClearTone` 方案编译会同时安排测试目标，测试目标可能先于应用模块开始编译。

```bash
xcodebuild -project ClearTone.xcodeproj -target ClearTone \
  -configuration Debug build CODE_SIGNING_ALLOWED=NO
```

脚本使用 **Apple Development 证书**签名，并启用 macOS 的强化运行时（hardened runtime）。要让分发的应用通过 macOS 的应用安全检查（Gatekeeper），应改用 Developer ID 证书签名并提交 Apple 公证。

## 开始使用

1. 本地辅助进程启动后，就可以点开头像进入登录页。请用手机上的网易云音乐 App 扫码，并在手机上确认登录。
2. 可以从搜索、发现或资料库选歌，再用播放栏和队列控制播放。
3. 可以在「本地音乐」导入文件或文件夹。曲库保存的是原文件路径，移动或删除原文件后，应用就无法按原路径播放。
4. 可以在设置中调整外观、播放音质、缓存、歌词和窗口行为。

即使从无损或 Hi-Res 音源下载，应用也会用有损 Opus 编码缓存文件。要让某首歌跳过缓存，可以点击播放栏或「正在播放」页的音源标签，再选一种在线音质。账号或曲目没有相应音质的播放权限时，网易云服务可能返回较低音质的音源。

## 本地数据与辅助进程

macOS 应用会把网易云请求发给本机的 Node.js 辅助进程，再由辅助进程访问网易云服务。

```text
SwiftUI / AppKit
      │
NeteaseProvider → HelperProcessManager
      │ HTTP · 127.0.0.1 · 随机端口 · X-CT-Token
      ▼
Node.js + NeteaseCloudMusicApiEnhanced → 网易云服务
```

- 辅助进程仅监听本机地址 `127.0.0.1`，每次启动都在 `21000–29000` 范围内随机选择端口，并生成一个 UUID 令牌。主应用通过 `X-CT-Token` 请求头发送令牌，辅助进程据此验证请求。
- 主应用通过 `X-CT-Cookie` 请求头传递网易云登录凭据。辅助进程随主应用退出，主应用发现它无法正常响应时会尝试重启它。
- macOS 应用在 App Sandbox 之外运行。
- macOS 版默认把**登录凭据以明文写入** `~/Library/Application Support/ClearTone/credentials.json`。澄音以 `0600` 权限写入该文件，仅授予文件所有者读写权限。如需把凭据交给系统钥匙串管理，可以在「设置 → 登录凭据」切换存储方式。
- 队列及本地曲库等数据保存在 `~/Library/Application Support/ClearTone/`，辅助进程日志位于 `~/Library/Logs/ClearTone/helper.log`。

提交问题前，要从附件中删去 Cookie、令牌和其他账号凭据。请勿上传 `credentials.json`，因为文件里的登录凭据可能被他人用来访问账号。

## 测试

请用离线测试脚本运行 macOS 测试。脚本会先编译 `ClearTone`，让 `ClearToneTests` 可以导入应用的 Swift 模块。测试中的队列和设置等数据都会写入临时目录。

```bash
xcodegen generate

# 重新构建并运行全部离线单元测试
./scripts/run-tests.sh

# 只运行指定测试类
./scripts/run-tests.sh PlayQueueTests
```

`--no-build` 会直接运行现有的测试包，所以应先确认测试包与当前源码一致。以下命令用已有的测试包重跑 `PlayQueueTests`。

```bash
./scripts/run-tests.sh --no-build PlayQueueTests
```

离线测试覆盖播放队列及播放状态、搜索及分页、歌词解析、接口路由、加密、封面和缓存。测试会用预设的接口响应和密文核对本地实现，并单独列出跳过的测试。真实账号登录、在线播放和网易云接口的当前可用性需要在联网设备上验证。

## 常见问题

### 辅助进程启动失败或提示 MODULE_NOT_FOUND

出现 `MODULE_NOT_FOUND` 时，通常可以重新运行 `./scripts/setup-helper.sh` 补齐依赖。可以先确认 `HelperRuntime/bin/node`、`HelperRuntime/api/app.js` 和 `HelperRuntime/api/node_modules/` 是否齐全，再从「设置 → 高级 → 诊断信息」和辅助进程日志查看启动错误。

如果签名后的 Node.js 直接退出且没有输出，可以用 `build-app.sh` 重新构建。脚本会授予 V8 引擎即时编译（JIT）所需的权限，并用启动自检确认签名后的辅助进程可以运行。

### 找不到开发证书

`build-app.sh` 会按 `project.yml` 中的团队 ID 查找 Apple Development 证书。出现错误时，要核对本机钥匙串里是否有该团队的有效证书。

### 签名提示 resource fork 或 Finder information

桌面等同步目录可能为构建产物加上扩展属性，导致签名工具报错。`build-app.sh` 会把应用复制到 `/tmp/cleartone-stage`，清理属性后再签名。测试脚本也会清理测试包的属性，并执行本地临时签名（ad-hoc 签名）。

### Metal 工具链导致构建失败

Metal 编译报错时，应先用 `xcodebuild -version` 确认命令行选中了完整 Xcode，再检查 Metal 编译工具是否已安装。测试脚本也要先编译应用，所以应先解决 Metal 构建错误再运行测试。

### 无法播放，或音质与设置不同

如果在线歌曲无法播放，应检查网络、登录状态和歌曲的播放权限。播放页标出缓存音源时，应用正在使用本地音频文件。可以为这首歌单独选择在线音质，以跳过缓存并重新请求音源。

### 频谱没有随歌曲变化

播放器无法取得可供分析的音频采样时会显示环境动画，因此画面可能不会随歌曲节奏变化。

## 项目结构

```text
ClearTone/
  App/                 # 应用入口、窗口、菜单、共享状态
  Core/                # 模型、网络、持久化、安全、搜索状态机、日志
  Providers/           # 网易云与本地音乐接入；Demo 仅供测试夹具
  Playback/            # 播放控制、队列、音质与音频缓存
  Features/            # 搜索、发现、资料库、歌词、社区与设置等页面
  DesignSystem/        # 颜色、排版、间距、本地化与封面组件
  Rendering/           # Metal 背景、shader 与频谱处理
  Resources/           # 应用资源及打包的辅助进程
Tests/                 # XCTest 单元测试
scripts/               # 环境准备、构建与测试脚本
docs/                  # 架构、接口能力、验证记录与设计资料
project.yml            # XcodeGen 工程配置
```

Apple 版的 `Providers/Netease/` 包含网易云请求与加密代码。iPhone 和 iPad 版通过 `NeteaseDirectTransport` 发送请求，`NeteaseCrypto` 负责加解密，`OrderedJSON` 用来按接口要求保留 JSON 字段顺序。

## 更多文档

- [开发约定](AGENTS.md)
- [架构说明](docs/architecture.md)
- [API 能力说明](docs/api-capabilities.md)
- [验证记录与手工检查项](docs/verification.md)
- [性能说明](docs/performance.md)
- [UI / UX 记录](docs/ui-ux/README.md)

## 项目声明与第三方组件

澄音是独立开发的第三方客户端。客户端遵循网易云的会员、数字版权管理（DRM）和地区播放限制。音乐内容及相关权利归各自权利人所有。

仓库根目录没有项目自身的 `LICENSE` 文件。第三方组件的 MIT 许可适用于清单中对应的组件。[第三方组件及许可证](THIRD_PARTY_NOTICES)
