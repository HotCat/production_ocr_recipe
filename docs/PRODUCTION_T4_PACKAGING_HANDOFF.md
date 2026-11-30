# 给生产线 PC 上 Codex 的交接说明：同步更新、Tesla T4、四款应用包装文字校验

请在生产线 Ubuntu 24.04 PC 上完成下面的部署。用户已经要求同步源码、构建
更新、让共享 PaddleOCR 服务使用本机 Tesla T4，并在四款应用中启用额外的
**包装盒文字比对**。先检查本机现状，保留相机/PLC/银行/顺号参数和历史记录。
校准需要实际产品与正确的预设文字；不要把开发机坐标、相机名、PLC 地址、
GPU UUID 或测试预设直接套到生产线。

## 1. 确认版本与备份

仓库：<https://github.com/HotCat/production_ocr_recipe.git>

通常目录：`/home/hotcat/Downloads/production_ocr_recipe`。实际用户名或路径不同
时使用本机现有仓库。维护窗口内正常关闭 OCR 客户端和 launcher，让相机、
PLC 和数据库写入都退出。不要强杀正在检测产品的进程。先确认时钟正确，
保留时钟防回退数据库；不能通过删除数据库绕过启动保护。

```sh
cd /home/hotcat/Downloads/production_ocr_recipe
git status --short
git remote -v
git branch --show-current
git log -1 --oneline
systemctl --user cat paddleocr.service
nvidia-smi --query-gpu=index,name,uuid,driver_version --format=csv
```

确认 `origin` 是上述仓库，检查 `paddleocr.service` 是从源码目录还是独立离线
runtime bundle 启动。若使用 `production-paddleocr.service`，后文用该真实单元名
替换；同一端口只能有一个服务。若 unit 位于系统级，使用其实际管理方式。

备份以下本机目录（停止客户端/launcher 后复制；按 XDG/自定义路径调整）：

- `~/.config/production-ocr-launcher/`：程序清单、相机/PLC、JSON 调度参数。
- `~/ocrconfigs/`：五款应用参数；新包装参数也在这里。
- `~/.local/share/production-ocr/production-logs/`：默认 SQLite 生产记录和
  `clock.sqlite3`。若设置了 `OCR_PRODUCTION_LOG_DIR`，改用它；否则按
  `XDG_DATA_HOME` 调整 `.local/share`，同时检查服务/launcher 实际环境。
- `~/.config/systemd/user/paddleocr.service*` 及相关 drop-in。
- 仓库中忽略的 `stack.local.yaml`、`runtime-libraries.local.json` 和已验证的
  `apps/*/bin/Camera`（回滚备用）。

同时记录旧的 `git rev-parse HEAD`。不要上传生产参数、数据库、SDK、GPU runtime
或权重到 Git。如果存在本机源码修改，先查看差异并保存补丁/备份，明确如何合并。
不要 `git reset --hard`，不要覆盖本机配置，也不要盲目应用开发机的本地构建路径。

## 2. 同步源码并构建

在干净的 `main` 工作区上：

```sh
git fetch origin
git log --oneline HEAD..origin/main
git pull --ff-only origin main
```

如果当前分支不是 `main`、有未提交源码修改或历史分叉，先保留并处理这些差异，
不要强制切换或强制覆盖。更新后应包含以下文件：

```text
shared/production-log/PackagingTextVerification.hs
apps/Barcode+Sequence/src/BarcodeProduction.hs
apps/Barcode+Sequence+Barcode/src/DualBarcodeProduction.hs
apps/Barcode+Sequence+Engraving/src/BarcodeEngravingProduction.hs
apps/Engraving+Sequence/src/EngravingProduction.hs
```

检查本机现有 SDK、OpenCV 4.2 和 native 库路径。已经在这个目录正常构建的主机
通常可以继续使用原来的本地 Stack 配置。只有移动仓库或路径失效时才参考
[BUILDING.md](BUILDING.md) 重新生成，并保留本机额外的 vendor include/library
路径；不要照抄开发机 `/home/hotcat/Downloads/new3dvision/...` 路径。

```sh
scripts/build-all.sh
```

此命令逐个构建并安装五款应用。虽然四款功能有变化，但共享 SQLite 日志模块
也更新了，一并重建第五款 `Engraving+Compare`，保持部署一致。不要并行运行
同一应用的 Stack 构建和测试，避免临时注销依赖包造成测试误报。

这是**现有源码部署的更新流程**；`git pull` 不会下载编译器、SDK、Python venv、
CUDA 库或模型。缺少运行时的主机应使用已验证的离线发布包，不能依靠 Git 把
这些大文件补齐。现有可用环境不需要重新安装全部依赖。

## 3. Tesla T4 作为默认推理 GPU

检查 `nvidia-smi`，找到本机 Tesla T4 的 **UUID**（形如 `GPU-...`）。不要复制
开发机 UUID，也不要假定 T4 永远是物理 index 0。服务支持通过
`PADDLEOCR_GPU_VISIBLE_DEVICES` 隔离 GPU worker；选定的物理卡会在该 worker
内映射为逻辑 `gpu:0`。CPU worker 与桌面渲染不受这个局部选择影响。

对实际启用的用户级服务，新增或更新一个专用 drop-in，例如
`~/.config/systemd/user/paddleocr.service.d/90-production-t4.conf`：

```ini
[Service]
Environment=PADDLEOCR_DEVICE=cpu
Environment=PADDLEOCR_WORKERS=2
Environment=PADDLEOCR_CPU_THREADS=2
Environment=PADDLEOCR_GPU_MODE=required
Environment=PADDLEOCR_GPU_VISIBLE_DEVICES=GPU-替换成本机Tesla-T4的真实UUID
```

`required` 表示 GPU 必须就绪，否则服务报错；不会把包装校验静默降级到 CPU。
检查现有 drop-in、`ExecStart` 和命令行参数：显式 `--gpu-mode` /
`--gpu-visible-devices` 会覆盖环境变量，需要消除冲突。CPU 基础池仍保留两名
worker，**不要把基础 `PADDLEOCR_DEVICE` 改成 `gpu:0` 来代替独立 GPU worker**。

源码服务需要 `services/paddleocr_service/.venv-gpu/bin/python`；离线 bundle
需要其对应的 GPU runtime。先确认现有 runtime 已能做 CUDA 推理。若缺失，按
[GPU_OCR_DEPLOYMENT.md](GPU_OCR_DEPLOYMENT.md) 安装匹配的 runtime 或使用完整
离线 bundle。T4 和 RTX3090 使用兼容的已测试 Paddle CUDA 11.8 runtime/模型，
不需要为 T4 重新编译模型或生成 TensorRT 引擎；宿主机仍需兼容 NVIDIA 驱动。

本次四款客户端直接请求 `profile=chinese dispatch=gpu`，服务的中文模型必须是
**PP-OCRv6_medium_det + PP-OCRv6_medium_rec**。保留旧的 `legacy_en` v3 模型和
字典供主流程使用。权重、venv 和 CUDA 库不在 Git 中；不要退回挂载旧 Debian
磁盘。若生产线使用独立 runtime bundle，`git pull` 不会更新那个 bundle 的服务
源码，但本次请求使用已有的 Chinese/GPU 协议；确认它支持上述环境参数、v6
模型和 `op=status`，必要时更新完整 bundle 或其服务部署。

维护窗口内应用配置并检查：

```sh
systemctl --user daemon-reload
systemctl --user restart paddleocr.service
systemctl --user status paddleocr.service --no-pager
journalctl --user -u paddleocr.service -n 100 --no-pager
```

用实际服务环境中有 `pyzmq` 的 Python 查询状态（源码部署示例）：

```sh
services/paddleocr_service/.venv/bin/python - <<'PY'
import json
import zmq
with zmq.Context() as context, context.socket(zmq.REQ) as socket:
    socket.setsockopt(zmq.LINGER, 0)
    socket.setsockopt(zmq.RCVTIMEO, 10000)
    socket.setsockopt(zmq.SNDTIMEO, 10000)
    socket.connect('tcp://127.0.0.1:5555')
    socket.send_json({'op': 'status'})
    print(json.dumps(socket.recv_json(), ensure_ascii=False, indent=2))
PY
```

就绪后检查 journal 中 GPU worker 的实际设备名称，必须是本机 Tesla T4；用
`nvidia-smi` 交叉确认推理进程实际占用该卡。`dispatch=gpu` 日志只能证明请求
策略，不能单独证明物理卡型号。若 GPU 不就绪，修复驱动/runtime/模型后重试，
不要绕过检查或将失败结果判 OK。T4 需要适合持续负载的主动风道；完成生产
验收时同时检查温度和长时间运行稳定性。

## 4. Launcher JSON：保留原主流程策略，关闭调试模式

配置文件默认是 `~/.config/production-ocr-launcher/config.json`。更新源码不会
覆盖已有 JSON，手工合并必要字段，保留本机相机名、PLC IP/端口和程序清单。
不要用 `launcher/defaults.json` 整份覆盖已有文件。

- 生产运行顶层 `"debug_mode": false`。调试验收可以临时 `true`，但恢复生产前
  必须切回 false 并重启应用；true 不连接实际 PLC，只模拟触发/输出。
- `Engraving+Compare` 的程序项保持 `"ocr_dispatch": "gpu"`。
- 四款旧主流程可保留当前 `ocr_dispatch`（通常 `cpu`）及 `use_angle_cls` 设置。
  它们新加的**包装文字检查始终独立请求 GPU 中文 v6**，不受主流程 `cpu` 设置
  影响。如果用户还希望主流程一起用 T4，才把相应程序项的 `ocr_dispatch` 改成
  `gpu`；不要把“包装步骤用 T4”误理解成必须改变全部旧主流程。
- 这些调度/angle 参数仍是 JSON-only；不需要新增 launcher UI 控件。

修改后运行 `launcher/.venv/bin/python -m launcher --check-config`。
重启 launcher，再启动应用，让它们加载新的源码/参数。已运行的进程不会自动
载入重编译的二进制、修改后的 JSON 或参数文件。

## 5. 在四款应用校准并启用额外判定

| 应用 | 标题顺序 | 包装参数文件 |
| --- | --- | --- |
| 条码 + 序列号 (`Barcode+Sequence`) | 包装盒文字比对 → 条码识别 | `~/ocrconfigs/sequence/packaging-text.cfg` |
| 双条码 + 序列号 (`Barcode+Sequence+Barcode`) | 包装盒文字比对 → 条码识别(包装) → 条码识别 | `~/ocrconfigs/doublebarcode/packaging-text.cfg` |
| 条码 + 序列号 + 刻字 (`Barcode+Sequence+Engraving`) | 包装盒文字比对 → 序列号识别 → 条码识别 | `~/ocrconfigs/sequence2/packaging-text.cfg` |
| 刻字 + 序列号 (`Engraving+Sequence`) | 包装盒文字比对 → 序列号识别 | `~/ocrconfigs/sequence3/packaging-text.cfg` |

每款应用首次默认**不启用**，避免在未校准 ROI 时错误投入生产。用户要求生产线
全部启用，因此逐款完成以下操作并确认最终为开启状态；仅更新代码/展开标题
不会自动启用：

1. 放入真实产品，展开 **包装盒文字比对**，打开 **包装盒预览**。
2. 移动/缩放独立预览窗口选择包装印字区域。调整 ratio、scale、offSet；scale
   先从 1 开始，按真实印字清晰度调整，避免无必要的大图导致额外延迟。
3. 填写此应用/产品实际需要的 **预设文字**。如果用户尚未提供文本，先完成
   独立于文本的部署工作，再询问实际预设，不要使用默认测试内容代替产品要求。
4. 点击 **评估**：确认完整 OCR 文本、匹配与正确的 ROI。评估即使关闭开关也
   可执行，它不会改变生产计数、顺号或 PLC 输出。
5. 勾选 **启用包装盒文字比对**，点击 **保存参数**，正常退出并重开，确认开关、
   预设和 ROI 均恢复。开关切换会立即保存，但 ROI/预设仍要通过保存参数保存。
6. 设置原有起始号、顺号范围、银行/Reverse 等，再用 **检测一次** 或调试模式的
   **触发modbus** 验证完整生产判定。检测一次是生产动作，会影响计数/日志，
   非调试模式下会写 PLC；先在离线调试/获准的维护条件下验证。

文字匹配沿用预设工具：**规范化后的预设必须是 OCR 文本的子串**；忽略空白，
中文冒号 `：` 与英文 `:` 等价；保留大小写及其他标点。允许周围额外文字，
不做模糊匹配、字符替换或包装文字顺号检查。空预设、空识别、无效 ROI、
GPU/服务失败均为 NG。

开启后最终 OK 要求原有主流程全部通过 **并且** 包装文字通过。包装 NG 时
不能提前显示 OK、不能推进顺号。等待完整结果时显示黄色；一次触发只能有
一次最终计数/PLC 输出。运行日志必须出现“包装盒文字比对开启：已调度GPU OCR”
以及 `[PaddleOCR] ... profile=chinese ... dispatch=gpu`。SQLite/launcher 历史
应记录本次开关状态、预设、识别文本和 NG 原因。双条码仍逐字比较两个完整
条码；条码+刻字仍保留银行 16/12 位规则。

## 6. 验证、验收与交付记录

自动化测试不打开相机或写物理 PLC。逐个运行，避免同项目构建/测试争用：

```sh
scripts/test-app.sh Barcode+Sequence
scripts/test-app.sh Barcode+Sequence+Barcode
scripts/test-app.sh Barcode+Sequence+Engraving
scripts/test-app.sh Engraving+Sequence
scripts/test-production-logs.sh
launcher/.venv/bin/python -m unittest discover -s launcher/tests
```

GPU 就绪后，四款应用分别运行自己的
`tests/run_packaging_preview_tests.sh --real`（从仓库根目录用完整相对路径）。
它用生成的中文标签测试真实客户端/GPU，不触碰生产产品、相机或 PLC。
真实生产速度取决于本机 T4、ROI/scale 和其他请求；不要把开发机约 32–38 ms
的样例结果当作产线保证。

使用实际产品验收每款应用：

- 主流程正确 + 包装印字包含正确预设 → 一次 OK，顺号只前进一步。
- 主流程正确 + 包装错字/缺字/不包含预设 → 一次 NG，顺号不前进。
- 包装正确 + 原主流程错误 → NG；包装通过不能绕过条码/刻字/顺号检查。
- 禁用包装 → 日志明确跳过，只保留原流程；验收后按用户要求**重新启用并保存**。
- OCR 未结束时不能提前出 OK；反复触发不能覆盖当前产品或复用评估旧结果。
- 完成实际 PLC 验收后，确认 `debug_mode=false`、服务 T4 就绪、四个包装开关
  都开启，重启后的配置和历史记录一致。

交付时报告 `git rev-parse HEAD`、五款应用构建结果、T4 型号/UUID、服务启动路径、
各应用实际开关/预设/ROI参数文件、测试结果、实际产品/PLC验收结果及待处理问题。
如果尚未进行物理验收，明确注明，不要声称已经验证产线 OK/NG。

回滚时关闭客户端/launcher，恢复旧二进制和备份的参数/服务配置；源码回到已记录
的发布版本应使用独立检出或经过审核的操作，保留新生成的生产日志和时钟状态。
不要在回滚中删除历史记录。已有 SQLite 表会由新 writer 自动添加包装列；
旧记录保留，launcher 也兼容尚未迁移的只读历史库。
