# 外部系统黑盒诊断与当前阻塞点

> 本文档只保留无法在仓库内自证的 **Windows SDK / COM / Store / Explorer / 发布环境外部行为**，以及尚未解决的真实技术卡点。

## 1. Windows SDK `wincodec.h` 提取脚本
修改 `lib/services/decoders/wic_ffi.dart` 的 COM 接口绑定前，先从本机 SDK 头文件核对方法顺序与 IID，切勿凭记忆填写：

```powershell
$h = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\Include" -Recurse `
       -Filter 'wincodec.h' | Select-Object -First 1
$c = Get-Content $h.FullName -Raw

# 方法顺序
function Methods($iface){
  $m=[regex]::Match($c,"(?s)$iface\s*:\s*public\s+(\w+)\s*\{(.*?)\n\s*\};")
  Write-Output ("  : {0}" -f $m.Groups[1].Value)
  $i=0
  foreach($mm in [regex]::Matches($m.Groups[2].Value,'STDMETHODCALLTYPE\s+(\w+)\s*\(')){
    Write-Output ("    +{0}  {1}" -f $i,$mm.Groups[1].Value); $i++
  }
}
Methods 'IWICBitmapSourceTransform'

# IID
[regex]::Match($c, 'MIDL_INTERFACE\("([0-9a-fA-F\-]+)"\)\s*\r?\n\s*IWICBitmapSourceTransform\s*:')
```

## 2. WIC COM 与微软商店扩展排障启发式
- **调 A 方法却报只可能来自 B 方法的错误 → 先查 vtable 偏移**：例如 `Initialize` 报 `WINCODEC_ERR_NOTINITIALIZED (0x88982F0C)` 或 `FormatConverter.Initialize` 一律 `E_INVALIDARG`，通常是基类漏方法致全体偏移（历史上漏 `IWICBitmapSource::GetResolution`）。
- **所有文件 out 参数都读出 `1876804388`（`0x6FDDC324`）并在后续 `arena.releaseAll()` 崩 `0xC0000374 STATUS_HEAP_CORRUPTION` → 查 IID 错指**：`0x6FDDC324` 是所有 WIC PixelFormat GUID 的首 dword，意味着 `QueryInterface` 返回了错接口，把 16 字节 GUID 写进了 4 字节 out 参数。
- **绝不信任注册表判断解码能力**：微软商店图像扩展（`HEIFImageExtension`、`HEVCVideoExtension`、`AV1VideoExtension`、`RawImageExtension`、`WebpImageExtension`、`JPEG-XLImageExtension`）损坏时会在注册表残留完整的 CLSID 与 `Patterns` 空壳，必须用 COM `CreateComponentEnumerator` + 真实解码成功来确认能力。
- **微软 JXL 解码器实测事实**：裸码流（`FF 0A`）与 ISOBMFF 封装均可正常解码，不仅限于 ISOBMFF。

## 3. Windows Shell / Explorer / cmd 与发布外部怪癖
- **`setup.bat` 必须纯 ASCII**：双击运行时初始代码页为 936，cmd 在 `chcp 65001` 下解析含中文行会发生字节错位并把半行当命令执行；中文界面全部放在带 UTF-8 BOM 的 `assoc\setup.ps1` 中（编码已由 `test/architecture_invariants_test.dart` 守护）。
- **Explorer 批量转换右键菜单**：
  - 多选文件时 Explorer 会**为每个文件各启一个进程**，由第一个进程占住端口 `47824`（`kBatchPort`）接收其余进程转发的路径。
  - 注册表必须写 `MultiSelectModel=Player`，否则选中超过 15 项时右键菜单会自动消失。
  - 挂在 `HKCU\Software\Classes\SystemFileAssociations\<.ext>\shell\LimeImage.Batch` 下，免管理员权限且不影响用户默认看图关联。
  - 右键盘符根目录空白处传 `"C:\"` 时，Windows 参数解析会把 `\"` 视作转义引号导致进程收到 `C:"`（`BatchState.addPaths` 专门还原为 `C:\`）。
  - Windows 11 经典 shell 动词默认折叠在「显示更多选项」（Shift+F10）中。
- **发布与签名备忘**：
  - 正式发版只需推 `v*` tag，`--build-name` 自动覆盖版本号，无需手改 `pubspec.yaml` 的 `version:`。
  - `release.yml` 中的 `flutter analyze` / `flutter test` 刻意保留 `continue-on-error: true` 为软检查，严格门禁由 `ci.yml` 承担。
  - 未做 Windows 代码签名与 macOS 公证（首次运行触发 SmartScreen / Gatekeeper 属预期）。
  - 若未来恢复 Linux 打包，runner 须固定 `ubuntu-22.04`（glibc 2.35 兼容下限，高版本产物在低版本系统会报 `GLIBC_2.38 not found`）。

## 4. 当前真实未完成的技术阻塞点
1. **动图 AVIF / HEIC 帧延迟**：`WicDecoder` 目前写死 100 ms，缺真实多帧样本用 `IWICMetadataQueryReader` 实测容器查询路径（GIF / WebP 走 Skia 不受影响）。
2. **RAW 内嵌预览未在真机样本上验证**：`EmbeddedPreviewDecoder._largestEmbeddedJpeg` 尚未用真实 CR2 / NEF / ARW 测试；佳能 CR3 为 ISOBMFF box 结构，当前线性 JPEG 扫描可能取不到预览。
3. **HDR / EXR 浮点截断与 ICC 色彩管理**：目前统一输出 sRGB 8-bit，等待 Flutter `ui.ColorSpace` / wide-gamut 支持成熟前不建议硬做。
4. **多格式黄金样本回归**：`tool/decoder_probe.dart` 依赖临时目录 `%TEMP%\limeimage_codec_probe\`，若需防 Windows 更新破坏 WIC，可沉淀极小样本至 `test/fixtures/` 做 PSNR 矩阵回归。
5. **非 Windows 系统解码器候选**：Linux 可用 FFI 直调 GTK3 已链接的 `gdk-pixbuf`（`gdk_pixbuf_new_from_file_at_scale` 契合 bucket；装 `heif-gdk-pixbuf` 自动获得 HEIC/AVIF）；macOS 可接 Image I/O（覆盖 HEIC/RAW/TIFF/JXL/EXR）。
6. **已知待做体验增强**：超大图（>16k）分块 tile 渲染、无损旋转写回文件、SVG 缓存 `ui.Picture` 按帧重画、缩略图磁盘缓存（配合 RAW 预览收益最大）。
