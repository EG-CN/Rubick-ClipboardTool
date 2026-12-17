# 拉比克 RubickBoard

macOS 菜单栏剪贴板 + 截图工具箱：剪贴板历史（原生面板 / 底部 Dock / 全宽随手夹托盘三种形态）、区域截图与标注、长截图、屏幕录制（GIF/MP4）、划图取字与翻译、贴图钉桌。深黑奥术视觉（Arcane Obsidian），SwiftUI + AppKit + ScreenCaptureKit，零第三方依赖。

## 安装

```bash
git clone https://github.com/EG-CN/Rubick-ClipboardTool.git
cd Rubick-ClipboardTool
swift build
# 产物在 .build/debug/ClipboardTool，或运行 scripts/make-app.sh 打包成 拉比克.app
```

也可从 Releases 页下载已打包的 拉比克.app。

## 权限说明（首次启动引导）

| 权限 | 用途 |
|---|---|
| 屏幕录制 | 区域截图、长截图、屏幕录制的画面采集（不采集时不用） |
| 辅助功能 | 截图确认后模拟粘贴（⌘V）、贴图 ⌘C 复制 |

两个权限都只在本机使用，不上传任何数据。

## 快捷键速查（均可自定义）

| 功能 | 默认 |
|---|---|
| 主面板 | ⇧⌘Z |
| 区域截图 | ⌘⇧A |
| 划图取字 | ⌘⇧X |
| 划图翻译 | ⌘⇧D |
| 延时截图 | ⌘⌥⇧G |
| 长截图 | ⌘⇧L |
| 屏幕录制 | ⌘⌥R |
| 钉剪贴板贴图 | ⌘⇧P |
| 解除全部贴图鼠标穿透 | ⌥⌘P |
| 弹壳 Dock | ⌘⇧V |

标注器内：数字 1-7 切工具 · 8 编号说明 · 9 涂抹打码 · ⏎ 完成 · ⎋ 逐层退出 · ⌫ 删选中 · 单击选中拖移；工具条「美化」可加圆角/阴影/背景并实时预览。

截图选窗：⌘ 单击多个窗口加入/移出拼接集合，↵ 按包围盒深色拼合后进入标注。贴图右键：旋转 90° / 鼠标穿透 / 管理贴图（缩略图、显隐、关闭全部）。

## 隐私声明

- 剪贴板历史、截图、OCR、翻译缓存**全部保存在本机**（~/Library/Application Support/RubickScreenshotTest）
- 唯一的网络请求：自行配置的大模型翻译接口（默认关闭，Apple 离线翻译完全本地）
- 无遥测、无上报、无第三方依赖
