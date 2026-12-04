# BiliTV

**让 Mac 变成你的 Apple TV。**

没有 Apple TV，也能在大屏上用电视的方式看 Bilibili：打开 BiliTV，
拿起 iPhone，自带「遥控器」里就会出现一台名叫 BiliTV 的“Apple TV”——
滑动、点按、返回，和真机一样操作。没有网页套壳，没有鼠标键盘，
是坐在沙发上的用法。

> 非官方项目，与哔哩哔哩无关，详见 NOTICE.md。

**下载**：到 [Releases](https://github.com/cxiang519-gif/BiliTV/releases)
下载打包好的应用（macOS 14+、Apple Silicon），解压拖进「应用程序」即可，
首次打开需右键「打开」放行一次；也可以按下方说明从源码构建。

![详情页实拍：背景自动播放预览，大标题与胶囊按钮](docs/images/shot-detail.jpg)

## 使用体验

- **手机就是遥控器**：不用在手机上装任何东西。iPhone 的系统遥控器
  直接连上 Mac（首次配对 PIN 1111），触控面滑动移动焦点、点按打开、
  菜单键返回、TV 键全屏、电源键退出应用——键位和习惯都与 Apple TV
  对齐。播放时手机的音量键直接控制 Mac 的音量。

  ![iPhone 系统遥控器实拍：连接的就是 BiliTV](docs/images/shot-remote.png)
- **电视式界面**：照 Apple TV 自家应用的样子做的焦点货架界面：
  左侧边栏（搜索、热门、关注、直播、稍后再看、我的、设置），
  焦点卡片放大、亮边、扫光；主页大图跟着焦点换成当前视频的封面；
  进详情页，背景会自动静音播放预览，确认想看再点全屏。

  ![主页实拍：继续观看与热门推荐货架](docs/images/shot-home.jpg)

  ![侧边栏实拍](docs/images/shot-sidebar.jpg)
- **原生播放，画质不打折**：DASH 流在进程内转成 HLS 喂给系统
  AVPlayer，你的账号能看多高就播多高（大会员的 4K、HDR 含在内，
  服务器封顶多少就是多少）。倍速、清晰度、选集都在播放面板里
  用遥控滑动切换；拖动触控面擦带定位，停稳了才真正跳过去。

  ![播放实拍：弹幕与字幕](docs/images/shot-player.jpg)
- **弹幕是认真做的**：点播弹幕（滚动＋顶部/底部固定）走位图图层
  渲染，满屏也不卡；透明度、密度、显示区域全局可调。直播弹幕
  同样支持，进直播间自动连上，设置与点播共用一套。
- **内容齐全**：热门推荐、排行榜、关注动态、关注的主播直播、
  稍后再看、收藏夹、搜索，都在侧边栏里。续播不依赖 B 站的
  历史记录开关——应用自己记着你看到哪了，主页有「继续观看」一排。
- **细节**：用的时候显示器不会熄屏；稍后再看和直播列表每次进入
  都会刷新，不会留着已经下播/移除的条目；设置（弹幕三件套、
  默认倍速）是全局的，不用每个视频重设。

## 和同类项目的区别

- Danmu TV、ATV-Bilibili-demo 等 tvOS 客户端跑在真正的
  Apple TV 硬件上；BiliTV 让 **Mac 本身**当那台电视。
- Mac 上的其他 B 站客户端是桌面窗口应用，围着鼠标键盘设计；
  BiliTV 是十英尺界面，只为遥控器和沙发设计。
- 实现这件事的关键是一座自研的遥控桥（`bridge/`）：它让 Mac 在
  局域网里以一台 Apple TV 的身份出现，iPhone 的系统遥控器
  才会认它。

## 构建

需要 macOS 14+、Xcode 命令行工具、Rust 工具链、git。

```sh
./build.sh
```

脚本会克隆 [DanmuTV](https://github.com/CurryFishBalls9527/DanmuTV)
（钉在 commit `d28b8ae`，取用它的 BiliKit 网络库），打上
`patches/` 里的两个小补丁，构建 `bridge/` 里的遥控桥和
`app/` 里的应用本体，组装出 `BiliTV.app`。默认临时签名；
设置 `SIGN_IDENTITY` 可用自己的签名身份（稳定身份能让
系统权限在重新构建后保留）。

## 使用

1. 打开 `BiliTV.app`，按提示授予「辅助功能」权限（遥控桥接收
   输入需要它）。
2. 在侧边栏的个人页扫码登录你的 B 站账号。能播的最高画质由
   B 站服务器按你的账号决定。
3. 在 iPhone 上打开「遥控器」（控制中心），选 **BiliTV**，
   首次输入 PIN **1111**。

## 仓库布局

- `app/` — SwiftUI 应用本体：焦点引擎、货架界面、播放器、
  弹幕渲染、账号管理。
- `bridge/` — [atv-core](https://github.com/corvofeng/atv-core)
  的自研 fork（MIT）：讲 Apple TV 的遥控协议（MRP + Companion），
  把触控流和按键喂给应用。本地改动包括输入层、按 iPhone 实际
  重连节奏调过的会话时序，以及删掉的调试网页界面与安卓目标。
- `patches/` — 给 BiliKit 的两个补丁：合并流多段拼接；
  以及一个默认平台的合并流请求变体（个别视频在 html5 变体上
  会返回 404）。
- `tools/makeicon.swift` — 生成应用图标。

## 许可证

GPL-3.0（见 LICENSE）。应用链接了 GPL-3.0 的 BiliKit，
故整体以 GPL-3.0 发布；桥的上游部分保持 MIT，
出处见 NOTICE.md。
