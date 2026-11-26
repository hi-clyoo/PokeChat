# PokeChat · Rust 版

给**原生宿主**（例如 Artilume Studio 桌面端）嵌入用的 PokeChat 核心库。

原版 PokeChat 是浏览器覆盖层（`pokechat.js`）+ Python 服务；原生应用没有 DOM，用不了覆盖层，
所以这里用 Rust 提供同一套**数据与队列语义**，宿主自己画浮窗和拾取覆盖层。

## 与 JS / Python 版的兼容性

- **条目 JSON 完全一致**：`ts` / `path` / `selector` / `name` / `text` / `note` / `conclusion`，
  字段缺省有 `#[serde(default)]`，`conclusion` 只在完成后写入。
- **目录协议完全一致**：

  ```text
  data/<ts>.json          pending（agent 还没看到）
  data/processing/        agent 正在处理
  data/done/<ts>.json     完成，JSON 里带 conclusion
  ```

  `queue.json`、隐藏文件、非 `.json` 文件都会被跳过，规则与 `scripts/watch.py` 相同。
- 因此 `scripts/watch.py`、`server.py` 和前端都不用改，Rust 宿主写出的反馈它们直接能消费。

## API

| 类型 | 作用 |
|---|---|
| `Feedback` | 一条反馈；`new` / `with_component` / `with_text` / `with_note` / `is_actionable` / `is_complete` |
| `Store` | 收件箱；`pending_files` / `load` / `save_pending` / `move_to` / `complete` |
| `Registry` + `Target` + `Bounds` | 每帧可拾取组件表与命中测试（取**面积最小**的包含点） |
| `timestamp_utc` | 生成 `YYYYMMDD-HHMMSS` 形式的 `ts`（UTC；格式与前端一致） |

## 宿主怎么嵌

```rust
use pokechat::{Bounds, Feedback, Registry, Store, Target, timestamp_utc};

// 1. 每帧重注册：画到哪个控件就登记哪个（父在前、子在後也没关系，pick 取最小面积）
registry.clear();
registry.register(Target::new(
    "tool.rect",
    "左轨 > 矩形",
    "矩形",
    Bounds::new(rect.left(), rect.top(), rect.right(), rect.bottom()),
));

// 2. 反馈模式下点击 → 命中组件 → 生成条目
if let Some(target) = registry.pick(pointer.x, pointer.y) {
    let feedback = target.describe(
        Feedback::new(timestamp_utc(std::time::SystemTime::now()), "design")
            .with_text("矩形")
            .with_note("按钮太窄了"),
    );
    // 3. 写入收件箱；agent 处理后用 store.complete(file, "已加宽") 收尾
    store.save_pending(&feedback)?;
}
```

## WebView 容器 PoC（`pokechat-webview/`，已验证）

2026-11-26 的方向调整：**UI 统一为一份 JS 实现**（根目录 `pokechat.js`），Rust 宿主不再自己画界面，
而是用 `wry`（Windows = WebView2）子窗口承载 JS UI + 复用本 crate 的 `Registry` 做原生拾取。

PoC crate [`pokechat-webview/`](pokechat-webview/README.md) 已实测通过：

- `wry 0.58.1` + `winit 0.30` 宿主，以及可选的 `eframe/egui-wgpu 0.36` 宿主
- 自检各 **9/9 PASS**：子窗口 z-order（系统保证）、输入整块归 WebView、`set_bounds` 精确跟随、
  JS↔Rust 双向 IPC、宿主事件循环不阻塞、DPI（96/100%）一致性
- 截图证据：[pokechat-webview/docs/egui-host-window.png](pokechat-webview/docs/egui-host-window.png)

**边界**：真实鼠标点击未注入（用同一 JS handler 的程序化点击验证）；高 DPI / 多显示器 /
多 WebView 并发 / 透明 WebView 未验证。下一步是把 PoC 抽成 `PokeOverlay` 胶囊，
并把桥协议切到 `docs/upgrade-plan.md` §3.3 的 NDJSON 协议。

> 它 **不影响** 本 crate：`rust/Cargo.toml` 未改动，`cd rust && cargo test` 仍是 9 单元 + 4 集成全过。

## 现状

- ✅ `model`（条目与 JSON）、`store`（文件队列）、`registry`（命中测试）、单元与集成测试。
- ✅ WebView 容器可行性（`pokechat-webview` PoC，见上）。
- ⏳ 抽 `PokeOverlay` 胶囊 + 接真实 `pokechat.js`（JS 单源 UI 的 Rust 端）。

## 构建 / 测试

```bash
cd rust
cargo test

# WebView 容器 PoC（独立 crate，联网拉 wry 依赖）
cargo check --manifest-path pokechat-webview/Cargo.toml
cargo run  --manifest-path pokechat-webview/Cargo.toml --bin pokechat-webview-poc -- --self-test
```
