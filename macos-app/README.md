# macos-app — iAP2Loc 的原生 macOS 外壳

把 `iap2loc serve` 的 Web 控制台装进一个真正的 Mac 窗口，并把后端进程的生命周期
收进窗口本身：打开即用，关窗即全关。

```
┌──────────────────────────────────────────┐
│ iAP2 定位控制台 — C8:D0:83:94:1E:CD      │ ← 原生 NSWindow
│ C8:D0:83:94:1E:CD · 等手机请求定位       │ ← 工具栏状态
├──────────────────────────────────────────┤
│                                          │
│        WKWebView 装的 Web/ 控制台        │ ← 复用上游界面
│                                          │
└──────────────────────────────────────────┘
         │ 子进程
         ▼
   iap2loc-backend serve --fixed-identity --fixed-adapter
```

## 为什么是"外壳"而不是改 C#

`iap2loc serve` 已经把所有能力暴露成 HTTP 接口（`/api/state`、`/api/sessions`、
`/api/target`、`/api/stop-all`、`/api/devices`），Web 界面本身就是这些接口的一个客户端。
所以本目录**不改动任何 C# 代码**，只新增一个客户端 + 进程管理层，负责：

| 职责 | 实现 |
|---|---|
| 打开即连 | 带 MFi 身份 `POST /api/sessions`，等到 `auth=True` |
| 关闭全关 | `Process.terminate()` → 3 秒后 `SIGKILL`，端口与会话一并释放 |
| 坐标记忆 | 轮询 `/api/state` 存 `last-target.json`，启动后 `POST /api/target` 恢复 |
| 系统蓝牙连接 | `IOBluetooth` 的 `openConnection()`（网页做不到这一步） |
| 身份自动绑定 | 页面加载后注入 JS，把 `Resources/identity` 填进「MFi密钥」输入框 |
| 表单/地图同步 | 注入 JS 把服务端真实坐标写回表单并把地图居中 |
| 永不改动蓝牙地址 | 后端以 `--fixed-adapter` 启动 |

## 构建

```bash
./build.sh              # → ./build/iAP2Loc.app
./build.sh --install    # → /Applications/iAP2Loc.app
```

前置条件：

1. **Xcode Command Line Tools**（需要 `swiftc`）
2. **上游后端二进制**：优先用 `vendor/` 缓存，否则从 `/Applications/iap2loc.app`
   提取并缓存到 `vendor/`
3. **MFi 身份**：`~/identity/{identity.pk8, certificate.p7b}`

`vendor/`（77MB 上游二进制 + dylib）和 `build/`（产物内含身份材料）都在
`.gitignore` 里——**上游二进制和 MFi 身份都不属于源码，不要提交**。

## 已知限制

- 后端的 `WebServer` 硬编码监听 `0.0.0.0:8737`，局域网内其他设备也能访问且无认证。
  在不改源码的前提下无法收敛到 `127.0.0.1`，建议用系统防火墙限制。
- 页面注入依赖 `index.html` 里 `lat` / `lon` / `identity` / `apply` 这几个 DOM id。
  上游若改版换 id，注入会静默失效（app 仍可运行），排查看
  `~/Library/Application Support/iap2loc/shell.log`。
- `vendor/` 里的后端是构建时的版本快照。上游发新版需手动替换后重新构建。
