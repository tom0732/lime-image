# 架构取舍与实测权衡（Why NOT X）

> **说明**：所有可执行架构约束（枚举穷举、纯 Dart 边界、双通道不变量、序列化同步、跨语言键名/CLSID/扩展名一致、打包编码与布局）均已由 `analysis_options.yaml` 与 `test/` 强制守卫。本文档仅记录**无法从代码与测试反推的负向决策与实测数据**，避免后续改动重走被证伪的方案。

## 1. 为什么不用状态管理框架（Provider / Riverpod 等）
- 单窗口、浅状态树、平移缩放高频逐帧更新；引入通用状态框架容易在拖拽热路径上造成整树重建。
- `ViewerState` 采用**双通道通知**：结构变更走 `notifyListeners()`，平移/缩放只递增 `transformTick` 驱动 `ImagePainter` 重绘（由 `test/render_perf_test.dart` 守卫）。

## 2. 为什么默认文件列表不过滤不可解码文件
- `kKnownImageExtensions` 用于列文件，`decodableExtensions` 由 `DecoderRegistry.initialize()` 运行时按实际可用后端填充。
- 默认不过滤的原因：目录里「少列文件导致翻页断档」比「切到该图时明确提示无法解码」更让用户困惑；仅当用户显式开启 `settings.hideUndecodableFiles` 时才过滤。

## 3. 为什么外部解码用常驻 worker isolate 池而非 `Isolate.run`
- Windows COM 的 `CoInitializeEx` 须按线程/isolate 各自初始化。
- `DecodePool` 的常驻 worker 各自持有 per-isolate COM 状态与 `IWICImagingFactory`（退出前通过 `null` 消息 `dispose()`），避免每张图重付初始化开销。
- 若 worker 池启动失败，刻意退回主 isolate（`_decodeInline` 并在 `mainIsolateDecodes` 记账供设置页标红告警），宁可卡顿也要保证能看图。

## 4. 为什么解码链采用「内嵌预览 → 原生/WIC → ffmpeg」且禁 `image` 包
- **内嵌预览是第一优先级快路径**，不是锦上添花：PSD 缩略图 2 ms vs ffmpeg 89 ms vs `image` 包 AOT 594 ms。
- **禁纯 Dart `image` 包**（`test/architecture_invariants_test.dart` 守卫）：它覆盖的格式 WIC + ffmpeg 全都有且快 6~7 倍；注意 Dart AOT（Flutter release）比 JIT 更慢（594 ms vs 452 ms）。唯一差异化场景是关闭「最大化兼容性」保存的无合成图 PSD 图层合成，等有真实用户反馈再考虑作为最低优先级 isolate 兜底。
- **ffmpeg 仅兜底且 stdout 直出 RGBA**：进程 spawn 有 ~30 ms 硬成本；绝不走 PNG 中转（24MP PNG 编码耗时 300~800 ms）。
- **单帧解码/抽图禁止 `-hwaccel d3d11va`**（`test/decoders_test.dart` 守卫）：D3D11 设备初始化开销远超解码收益，单帧实测反而慢 3 倍（**366 ms vs 121 ms**）。

### 实测基准（Windows 11 25H2，ffmpeg full build）

同源 1500×1000（同一张图四种编码，WIC 解码）：

| 格式 | 体积 | WIC 全分辨率 | 缩到 0.34× | 结论 |
| :--- | ---: | ---: | ---: | :--- |
| JPEG | 562 KB | **9.5 ms** | 11.4 ms | 基线 |
| PNG | 2816 KB | 25.3 ms | 26.9 ms | — |
| WebP | 296 KB | 36.7 ms | 34.0 ms | — |
| JPEG XL | 641 KB | **77.2 ms** | 79.2 ms | 比 JPEG 慢 8×，24MP 外推 ~1.2 s，必须靠缓存与预取掩盖 |

PSD 1080×2404（11.69 MB）路径对比：

| 方案 | 耗时 | 缩放增量 |
| :--- | ---: | :--- |
| 内嵌缩略图（71×160） | **2.0 ms** | — |
| ffmpeg 纯解码（`-benchmark` rtime） | ~30 ms | — |
| ffmpeg 端到端（含 ~30 ms spawn） | 89 ms | `-vf scale` +4.6 ms |
| `image` 包 JIT | 452 ms | — |
| `image` 包 **AOT（= Flutter release）** | 594 ms | `copyResize` +65 ms |

`--target=1024` 实测区间：TIFF (WIC) 1.7 ms、JXL 96×64 (WIC) 1.3 ms、AVIF (WIC) 61 ms、PSD 缩略图 (embedded-preview) 4.4 ms、TGA/EXR/HDR/JP2/PCX/QOI/SGI (ffmpeg) 46–191 ms。

## 5. WIC 保留 `IWICBitmapSourceTransform` 与 `jp2` 的权衡
- **无普遍 shrink-on-load 加速**：本机实测 `IWICBitmapSourceTransform::GetClosestSize` 对 JPEG 也返回原尺寸（1500×1000 请求 1024 → 1500×1000），无 DCT 级降采样，实际都走 `IWICBitmapScaler` + `IWICFormatConverter`；保留 transform 路径只是「支持就用」，勿指望它提速。
- **保留 `jp2`**：多数机器 WIC 无 JP2 codec，会快速失败 ~1 ms 后降级 ffmpeg；保留以兼容装了 OEM JP2 codec 的设备。

## 6. 为什么明确不做视频解码（及将来真要做的红线）
- **有 ffmpeg ≠ 能播视频**：1080p60 RGBA 管道需 **497 MB/s**，8 秒（480 帧 × 8.29 MB）即 4 GB，会直接打爆 `ImageService` LRU。
- 若未来支持视频，**严禁塞进 `ImageService`**，必须独立 `video_view.dart` 并使用 `media_kit`（libmpv）走 Flutter `Texture` 零拷贝渲染（代价 bundle +40 MB）。
- 性价比更高的折中方向：视频仅作为可浏览条目（10% 处抽首帧 121 ms + ffprobe 元数据 + 磁盘缓存，双击交系统播放器），或识别手机 Live Photo / Motion Photo 尾部内嵌 MP4。
