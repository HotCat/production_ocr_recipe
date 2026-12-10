# 刻字与预设文字比对：检测不返回排查与修复

## 修复范围

`Engraving+Compare` 的生产检测仍只由 PLC 上升沿或明确的“检测一次”启动。
保持高电平不会重复检测；读取 PLC 失败时仍保留上次成功的电平，避免同一件产品重复判定。

结果窗口另有一个 ImGui 方波趋势图，绘制成功读取的 Modbus 触发高/低电平及真实时间间隔；
绿/红标记关联该触发周期的 OK/NG OCR 判定。缓冲大小由启动器配置 JSON 中该程序的
`production_plot_capacity` 控制，默认 10、允许 5–100；趋势只保留本次运行期间最近 N 个触发周期。
Modbus 读取失败时图表不伪造电平边沿，直到下次成功读取才继续。边沿时间是客户端成功采样时刻，
所以高/低间隔精度受相机帧率及 Modbus 轮询周期限制；图表用于发现时序和复位异常，不是硬实时示波器。

本次代码检查确认以下客户端漏洞，尚不能据此认定生产现场只有一种故障原因：

- “评估”占用原来的单一 OCR 槽位时，PLC 上升沿会被作为“忙”丢弃。
  现在评估和生产各有一个有界槽位，生产请求取得独立的当前图像和预设文字。
  评估不会占用生产的结果或向 PLC 写入结果。
- OCR worker 不完成时，没有独立的生产截止时间。
  现在使用单调时钟，默认 **10,000 ms** 后产生一次 NG，进入现有数据库、计数、显示及 PLC NG 路径。
  超时后的迟到结果不会写第二次 OK/NG，也不会覆盖新产品的显示。
- 超时的原生调用由客户端保留并观察结束，不在 UI 线程同步取消 safe FFI，
  也不会不断新建替代 OCR 调用。未退出期间新生产请求以 NG 结束；退出后后续请求自动恢复。
- 数据库写入异常以前可在 OCR 完成后中断 PLC 回复。
  现在错误可见，并禁止 OK、尝试发送 NG。如果磁盘/数据库损坏，当然无法保证数据库成功记录该错误；
  错误文字仍会写入运行日志及结果窗口。
- PLC 触发后构造 ROI 或复制图像的同步异常也会转成待处理的 NG，避免触发已经锁存、请求却没有进入队列。

默认原生 OCR 回复等待也由 120 秒改为 10 秒。可在启动器配置文件中该应用的
`environment` 对象设置（字符串值，不增加 UI 控件）：

```json
"environment": {
  "ENGRAVING_COMPARE_INSPECTION_TIMEOUT_MS": "10000"
}
```

这同时配置应用检测截止时间和默认 socket 回复等待。
已有 `PADDLEOCR_TIMEOUT_MS` 仍只覆盖 socket 回复等待，不能延长应用检测截止时间。
原生发送连接等待最多 5 秒，可能在应用已经产生 NG 后才完全退出。
以上应用截止时间由持续运行的 UI/camera 回调检查，不是外部硬件看门狗；
不能保证在整个 GUI、相机取帧、PLC I/O 或数据库操作阻塞时准时回复。

## 如何区分现场原因

启动器“运行日志”现在提供：

1. `[EngravingCompare] PLC trigger HIGH` / `LOW (rearmed)`：确认客户端实际看见的电平变化。
2. `inspection=N queued production=True timeout_ms=...`：确认生产请求已调度。
3. 同一 `inspection=N` 的耗时、完整预设/识别文字和 OK/NG（或超时原因）。
4. `[Modbus] ... output acknowledged` 或 `ERROR writing ...`：区分发送成功和 PLC 写入失败。
   这是 Modbus 请求响应确认，不等同于已验证输送带停止。
5. `ERROR reading trigger` / `trigger read recovered`：记录 PLC 通讯中断及恢复。

如果没有第 1/2 条，应检查相机回调是否还在执行，以及 PLC 触发脉冲和复位间隔。
如果窗口显示“PLC触发保持高电平”，PLC 必须将寄存器 0 从 77 清除，
并让客户端成功读到一次低电平后再触发；应用不会靠超时伪造低电平。
生产 OCR 已空闲、触发高电平超过 2 秒时，运行日志每个高电平周期只提示一次
`WARNING: PLC trigger is still HIGH with no production OCR pending`。
这能复现“预览正常、结果停留在旧值”的一种原因；如果 PLC 的短暂复位未被采样，
下一次 77 仍会被当作同一次持续高电平。必须检查 PLC 复位时序/通讯，
不能单靠 OCR 超时或客户端强制解除锁存解决。
如果有第 2 条没有完成，检查 UI 是否卡住；如果完成但第 4 条失败，检查 PLC/TCP。
保留同一故障前后的运行日志，才能确认现场实际原因。

## 构建和验证

```sh
cd ~/Downloads/production_ocr_recipe
scripts/test-app.sh 'Engraving+Compare'
scripts/build-app.sh 'Engraving+Compare'
scripts/test-debug-modbus.sh
```

回归包含评估与 PLC 重叠、单次超时 NG、迟到成功隔离、请求数量上限、自动恢复、
持久化异常，以及实际 Haskell/C++ ZeroMQ 请求被延迟时的截止时间和后续恢复。
Modbus 测试仅使用本机模拟 PLC，不连接生产设备。
构建后需要正常关闭并重新启动该应用才会使用新二进制。
