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

## 现状

- ✅ `model`（条目与 JSON）、`store`（文件队列）、`registry`（命中测试）、单元与集成测试。
- ⏳ egui 浮窗外壳与拾取覆盖层：目前在参考宿主（Artilume Studio · `crates/lg-ui/src/poke_ui.rs`）
  里实现，稳定后再抽到本目录，让宿主只依赖本 crate。

## 构建 / 测试

```bash
cd rust
cargo test
```
