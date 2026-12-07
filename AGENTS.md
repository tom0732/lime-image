# AGENTS.md — Lime Image 协作与云端验证规范

## 1. 禁止本地构建与静态检查
- 本机**未安装** Flutter / Dart SDK、CMake、MSVC 工具链。
- **严禁**在本地运行任何 `flutter *`、`dart *`、`cmake`、`ninja`、`msbuild` 命令。
- 所有格式化（`dart format --output=none --set-exit-if-changed lib test tool`）、`flutter analyze`、`flutter test` 与 Windows release 构建一律交由 GitHub Actions 完成。
- 修改 Dart 代码（`lib/`、`test/`、`tool/`）时须手动遵守 Dart 3.13 tall-style 80 列缩进与 `analysis_options.yaml` 规则。

## 2. 提交、推送与确认边界
- 每次改动完成后自动执行：
  1. `git status` 与 `git diff --stat` 复核改动范围，避免带入临时文件或无关修改；
  2. `git add <相关文件>`（确认无多余未跟踪文件后可 `git add -A`）；
  3. `git commit -m "<简洁中文说明>"`；
  4. `git push` 推送到当前远程分支（通常为 `origin main`）。
- **必须先向用户确认**：破坏性 Git 操作（`git push --force`、`git reset --hard`、`git clean`）以及推送 `v*` 发版标签（会触发 `release.yml` 创建 Draft Release）。

## 3. 推送后必须用 `gh` 跟踪云端流水线
- 每次 `git push` 后用 `gh` 跟踪至完成（带 `-R tom0732/lime-image` 以免存在多远程时指错）：
  ```powershell
  gh run list -R tom0732/lime-image --limit 5
  gh run watch <run-id> -R tom0732/lime-image --interval 10 --exit-status
  gh run view <run-id> -R tom0732/lime-image --log-failed
  ```
- 若云端任一步骤失败，拉取 `--log-failed` 修复并重复「提交 → 推送 → 跟踪」闭环，直至全绿；同一根因连续受阻 2~3 次时停止试错并向用户汇报。

## 4. 工具链硬约束
- **Flutter 版本锁死 `'3.47.2'`**：`.github/workflows/ci.yml` 与 `release.yml` 保持同步；Flutter 3.48 起 `material.dart` 新增废弃标记会令 `flutter analyze` 失败，非明确需求勿升级。
- **离线多语言重建**：增改 `lt(...)` 文案须同步 `tool/translations.tsv`（可选第 5 列手写繁中，留空由 OpenCC 自动转换），并用本机 `uv` 重新生成 `lib/l10n/translations.dart`：
  ```powershell
  uv run --no-project --with opencc-python-reimplemented tool/build_translations.py
  ```

## 5. 机器守卫与按需文档
- **架构与契约不变量已可执行化**（修改对应模块时直接以代码与测试为准）：
  - 枚举穷举与静态规则：`analysis_options.yaml`
  - 纯 Dart 边界、端口隔离、CI/打包约束、C++↔PS1↔Dart 跨语言同步：`test/architecture_invariants_test.dart`
  - `Settings` / `ConvertPreset` 序列化同步：`test/settings_serialization_test.dart`
  - 解码 / 渲染 / 翻译全量回归：`test/decoders_test.dart`、`test/render_perf_test.dart`、`test/localization_test.dart`
- **按需查阅**（仅在涉及架构取舍、解码/性能调优或 Windows 原生排障时读取）：
  - `docs/design-decisions.md` — 负向架构决策（为什么不做 X）与实测性能权衡
  - `docs/external-diagnostics.md` — Windows SDK `wincodec.h` 提取脚本、COM/Store/Explorer 外部怪癖与未完成阻塞点
