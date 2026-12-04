# AGENTS.md — Lime Image 项目开发与协作规范

本文档定义 AI Agent 在 `lime-image` 仓库中开发、提交与验证代码时必须遵守的规则。

## 一、核心开发规范（必须严格遵守）

### 1. 禁止在本地执行编译与构建命令
- **本机未安装编译环境**（无 Flutter / Dart SDK、CMake、MSVC 等构建工具链）。
- **严禁在本地运行任何构建、测试、格式化或静态检查命令**，包括但不限于：
  - `flutter build` / `flutter run` / `flutter test` / `flutter analyze` / `flutter pub get`
  - `dart format` / `dart analyze` / `dart test` / `dart run`
  - `cmake` / `ninja` / `msbuild`
- 所有格式检查、静态分析、单元测试及三平台编译验证，一律交由 **GitHub Actions 云端流水线**完成。
- 修改 Dart 代码（`lib/`、`test/`、`tool/`）时，请手动注意代码风格与缩进（2 空格、遵循 `flutter_lints` 与 `dart format` 习惯），避免触发 `ci.yml` 中严格的 `dart format --output=none --set-exit-if-changed lib test tool` 门禁失败。

### 2. 每次修改代码后，自动执行 `git add`、`git commit` 和 `git push`
- 每次完成代码修改后，由 Agent 直接负责提交并推送到远程仓库，以触发云端编译与验证：
  1. 执行 `git status` 和 `git diff --stat` 确认改动范围，避免提交临时文件或无关改动；
  2. 执行 `git add <相关文件>`（或确认无多余未跟踪文件后 `git add -A`）；
  3. 执行 `git commit -m "<简洁清晰的中文提交说明>"`（保持与仓库历史一致的中文提交风格）；
  4. 执行 `git push` 推送到当前远程分支（通常为 `origin main`）。
- **边界提醒**：上述免确认推送仅适用于常规代码修改后的普通 `git push`。若涉及破坏性 Git 操作（如 `git push --force`、`git reset --hard`）或推送 `v*` 发版标签（会触发 `release.yml` 创建 Draft Release），仍需先向用户确认。

### 3. 推送后使用 `gh` 命令跟踪 GitHub Actions 云端编译状态
- 每次 `git push` 之后，必须使用 GitHub CLI（`gh`）跟踪对应的 GitHub Actions 运行状态，直到云端流水线执行完毕并确认结果：
  - 查看最新触发的工作流运行记录：
    ```powershell
    gh run list --limit 5
    ```
  - 实时等待并跟踪指定 run 的执行结果：
    ```powershell
    gh run watch <run-id> --exit-status
    ```
  - 查看运行概况或拉取失败步骤日志：
    ```powershell
    gh run view <run-id>
    gh run view <run-id> --log-failed
    ```
- 若云端检查（格式化、静态分析、单元测试或 Windows/Linux/macOS 任一平台构建）失败：
  - 使用 `gh run view <run-id> --log-failed` 查看具体报错；
  - 定位并修复代码后，重复执行「提交 → 推送 → `gh` 跟踪」流程，直至云端编译与检查通过（若同一根因连续排查受阻，及时向用户汇报日志与备选方案）。

---

## 二、项目技术栈与目录速览

- **应用定位**：极简高性能跨平台桌面图片查看器与批量转换工具（Windows / macOS / Linux），应用名 `lime-image`（Dart 包名 `limeimage`）。
- **核心框架**：Flutter Desktop（CI / Release 锁定 Flutter `3.47.2` stable，Dart SDK `^3.13.2`）。
- **主要依赖**：`window_manager`、`screen_retriever`、`desktop_drop`、`file_selector`、`path_provider`、`watcher`、`exif`、`xml`、`archive`、`ffi`、`flutter_svg`、`flutter_lints`。
- **原生与底层能力**：
  - **Windows WIC FFI**：`lib/services/decoders/wic_ffi.dart` 手写 COM FFI 绑定，解码 TIFF / HEIC / AVIF / JXL / DDS 及多种相机 RAW；
  - **Windows 资源管理器缩略图插件**：`windows/thumb/`（C++17 + CMake，静态链接 CRT，集成 `stb_image` / `tinyexr`），随 Windows 构建一并编出 `lime_thumb.dll`；
  - **可选 `ffmpeg` 兜底**：`lib/services/decoders/ffmpeg_decoder.dart`、`lib/batch/engine/ffmpeg_codec.dart`；
  - **离线多语言**：`lib/l10n/`（由 `tool/build_translations.py` 基于 `tool/translations.tsv` 生成）。
- **关键目录**：
  - `lib/`：主程序代码（`core/`、`models/`、`services/`、`state/`、`ui/`、`batch/`、`l10n/`）
  - `windows/`、`linux/`、`macos/`、`web/`：各平台壳工程与原生代码（含 `windows/thumb/`）
  - `packaging/`：Windows 文件关联/右键菜单脚本（`setup.bat`、`assoc/`）与 Linux `.desktop` 文件
  - `test/`：单元与组件测试
  - `tool/`：翻译构建脚本与解码探测工具
  - `docs/`：架构、解码、批量转换与发布文档（改核心逻辑前建议先读 `docs/architecture.md`、`docs/decoding.md`、`docs/release.md`）

---

## 三、CI/CD 与打包关键约束

1. **Flutter 版本锁定**：`.github/workflows/ci.yml` 与 `.github/workflows/release.yml` 均锁定 `FLUTTER_VERSION: '3.47.2'`（3.48 起 `material.dart` 废弃标记会导致 `flutter analyze` 失败），非明确需求勿随意修改。
2. **`ci.yml` 质量门禁**：
   - `push` 到 `main`/`master`、PR 或手动触发；
   - `analyze` 任务（`ubuntu-latest`）：`flutter pub get` → `dart format --output=none --set-exit-if-changed lib test tool` → `flutter analyze` → `flutter test`；
   - `build-check` 矩阵：`windows-latest`、`ubuntu-22.04`、`macos-15` 分别执行 `flutter build <target> --release`。
3. **`release.yml` 打包发布**：
   - 推送 `main` 分支、`v*` 标签或手动 `workflow_dispatch` 触发，三平台自动编译打包并上传至 Artifacts；仅 `v*` 标签触发时额外创建 **Draft Release**；
   - **Windows 布局不可破坏**：`setup.bat` 必须保持纯 ASCII 且与 `lime-image.exe`、`lime_thumb.dll` 同级，`assoc/` 在其旁；修改 `packaging/windows/` 路径时必须同步更新 `release.yml`；
   - **Linux 兼容性**：构建环境固定在 `ubuntu-22.04`（保证 glibc 2.35 兼容下限），打包时动态生成免 root 的 `install.sh`；
   - **macOS 产物**：在 `macos-15`（Apple Silicon）构建并执行 ad-hoc 签名，产出 `.dmg` 与 `.zip`。
