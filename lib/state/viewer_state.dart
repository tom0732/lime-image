import '../l10n/strings.dart';

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import '../core/platform_ops.dart';
import '../core/smooth_zoom.dart';
import '../core/strip_transform.dart';
import '../core/utils.dart';
import '../core/window_fit.dart';
import '../models/app_action.dart';
import '../models/enums.dart';
import '../models/settings.dart';
import '../services/folder_service.dart';
import '../services/image_service.dart';
import '../services/metadata_service.dart';
import '../models/image_metadata.dart';
import '../services/settings_service.dart';

/// UI 层需要提供的交互（对话框之类）
abstract class ViewerUiDelegate {
  Future<String?> pickImageFile();
  Future<String?> pickDirectory();
  Future<bool> confirmDelete(String name);
  Future<String?> promptRename(String currentName);
  void openSettings();
  void showHelp();
}

/// 图片变换状态（缩放 / 位移 / 旋转 / 翻转）
class ImageTransform {
  double scale = 1;
  Offset offset = Offset.zero;
  int quarter = 0; // 用户旋转，0..3
  bool flipH = false;
  bool flipV = false;

  void reset() {
    quarter = 0;
    flipH = false;
    flipV = false;
  }
}

class _ClickFlipAnchor {
  const _ClickFlipAnchor({
    required this.screenPos,
    required this.side,
    required this.epoch,
  });

  final Offset screenPos;
  final ClickPageSide side;
  final int epoch;
}

class ViewerState extends ChangeNotifier {
  ViewerState({
    required this.settingsService,
    required this.folder,
    required this.images,
    required this.marks,
    bool initialStageWindow = false,
  }) : _startupStagePending = initialStageWindow {
    mode = settings.defaultViewMode;
    folder.addListener(_onFolderChanged);
  }

  final SettingsService settingsService;
  final FolderService folder;
  final ImageService images;
  final MarksService marks;

  Settings get settings => settingsService.settings;
  ViewerUiDelegate? ui;

  // —— 视图状态 ——
  ViewMode mode = ViewMode.autoFit;
  final ImageTransform tr = ImageTransform();
  Size viewport = Size.zero;
  double devicePixelRatio = 1;

  DecodedImage? image; // 当前图
  DecodedImage? secondImage; // 双页模式的第二张
  Object? error;
  bool loading = false;
  int _generation = 0;

  // 锁定缩放（模式 2 / 5）
  // 位置不存绝对像素偏移，而存「落在视口中心的那个内容点」的归一化坐标，
  // 这样换图（同分辨率必然一致）、改窗口大小、进出全屏都能还原同一处画面。
  double? _lockedScale;
  Offset? _lockedAnchor;

  // 动图
  int frameIndex = 0;
  bool animPlaying = true;
  Timer? _animTimer;

  // 界面开关
  bool showExif = false;
  bool showGrid = false;
  bool showFilmstrip = false;
  bool showStatusPanel = false;
  bool closing = false;
  bool isFullscreen = false;
  bool isMaximized = false;
  bool alwaysOnTop = false;
  bool get markedOnly => folder.markedOnly;
  bool get flatMode => folder.flat;
  bool interacting = false; // 交互中（降低插值质量）
  Timer? _interactTimer;
  Timer? _qualityTimer;

  // —— 窗口自适应贴合状态 ——
  Rect? _workArea;
  Rect? _hostWindowBounds;
  Rect? _windowBounds;
  Rect? _appliedWindowBounds;
  bool _startupStagePending;
  bool _settingsModalOpen = false;
  bool _contextMenuOpen = false;
  bool _dialogOpen = false;
  bool _fileDragging = false;
  bool _stageDragging = false;
  bool _stagePointerCaptured = false;
  bool _switchingDisplay = false;
  int _stageDisplayTransferEpoch = 0;
  bool _overlayExpanded = false;
  Rect? _boundsBeforeOverlay;
  Rect? _pendingWindowBounds;
  bool _pendingBoundsCompensateOrigin = false;
  bool _pendingBoundsStripOrigin = false;
  int _pendingBoundsZoomEpoch = 0;
  int _zoomSessionEpoch = 0;
  Rect? _pendingOriginFrom;
  Rect? _pendingOriginTo;
  int _pendingOriginEpoch = 0;
  bool _pendingOriginClamp = false;
  bool _pendingOriginStrip = false;
  bool _applyingWindowBounds = false;
  DateTime? _programmaticResizeUntil;
  bool _needsWindowFitOnMetrics = false;
  bool _zoomSessionActive = false;
  Timer? _zoomSettleTimer;

  /// 常驻工作区透明舞台的局部矩形（相对 OS 窗口左上角）；
  /// 为 null 时表示当前处于普通窗口/全屏/最大化态，UI 直接铺满 OS 窗口。
  final ValueNotifier<Rect?> stageRectNotifier = ValueNotifier<Rect?>(null);

  bool get startupStagePending => _startupStagePending;

  /// 当前是否运行在 Windows 常驻工作区透明舞台模式（0 次 OS resize）。
  bool get isStageMode =>
      PlatformOps.supportsNativeStageWindow &&
      !closing &&
      !isFullscreen &&
      !isMaximized &&
      image != null &&
      _workArea != null &&
      _windowBounds != null;

  bool get _stageCaptureAll =>
      _contextMenuOpen ||
      _dialogOpen ||
      _fileDragging ||
      _stageDragging ||
      _stagePointerCaptured;

  // —— 单击翻页防脱靶（方案 A 窗口接鼠标 / 方案 C 光标吸附） ——
  Offset? _clickFlipHomeCenter;
  Offset? _lastClickFlipScreenPos;
  bool? _lastClickFlipGoPrev;
  Offset? _pendingCursorSnapLocal;
  Rect? _pendingCursorSnapBounds;
  int _pendingCursorSnapEpoch = 0;
  int _clickFlipEpoch = 0;

  bool get overlayModalOpen => _settingsModalOpen || showGrid;
  Rect? get workArea => _workArea;
  Rect? get windowBounds => _windowBounds;
  int get stageDisplayTransferEpoch => _stageDisplayTransferEpoch;

  // 幻灯片
  Timer? _slideshowTimer;
  bool get slideshowActive => _slideshowTimer != null;

  // HUD（独立通道，避免缩放/操作提示触发整棵树重建）
  final ValueNotifier<String?> hudNotifier = ValueNotifier<String?>(null);
  String? get hudMessage => hudNotifier.value;
  Timer? _hudTimer;

  // 动图帧号变化独立通道，避免 30~60fps 播动图时每秒重建整棵树
  final ValueNotifier<int> frameTick = ValueNotifier<int>(0);

  // 滚动模式
  final StripTransform stripTransform = StripTransform();
  double get stripZoom => stripTransform.scale;
  set stripZoom(double value) => stripTransform.scale = value;
  void Function(Offset delta)? stripWheelPan;

  // 平滑缩放回调（由当前挂载画布注册）
  void Function(double factor, Offset focal)? onSmoothZoom;
  void Function(double factor, Offset focal)? onStripSmoothZoom;
  void Function(Offset delta)? onWindowOriginShifted;
  void Function(Offset delta)? onStripWindowOriginShifted;
  VoidCallback? onCancelSmoothZoom;
  VoidCallback? onCancelStripSmoothZoom;

  bool get zoomSessionActive => _zoomSessionActive;

  void panStripBy(Offset delta) {
    stripTransform.offset += delta;
    markInteracting();
    _bump();
  }

  int comicJumpTick = 0;
  int stripFitTick = 0;

  void resetStripView() {
    onCancelStripSmoothZoom?.call();
    stripWheelPan?.call(Offset.zero);
    stripTransform.reset();
    stripFitTick++;
    _bump();
    notifyListeners();
  }

  // 过渡动画用：每次换图 +1
  int transitionKey = 0;

  /// 只影响绘制的变换变化（平移/缩放）走这个通道，避免整棵树重建
  final ValueNotifier<int> transformTick = ValueNotifier<int>(0);
  void _bump() => transformTick.value++;

  ImageMetadata? exifData;
  final metadata = MetadataService();
  bool _metadataDisposed = false;

  // ---------------------------------------------------------------------------
  // 生命周期
  // ---------------------------------------------------------------------------
  Future<void> initialize(List<String> args) async {
    showFilmstrip = settings.showFilmstrip;
    showStatusPanel = settings.showStatusPanel;
    alwaysOnTop = settings.alwaysOnTop;
    _primeViewport();
    final first = args.firstWhere(
      (a) =>
          !a.startsWith('-') &&
          (File(a).existsSync() || Directory(a).existsSync()),
      orElse: () => '',
    );
    try {
      if (first.isNotEmpty) {
        await open(first);
      } else if (settings.restoreLastImage && settings.lastImagePath != null) {
        if (File(settings.lastImagePath!).existsSync()) {
          await open(settings.lastImagePath!);
        }
      }
    } finally {
      if (_startupStagePending) {
        _startupStagePending = false;
        if (image == null && error == null) {
          _syncStageState();
          if (_workArea != null &&
              _boundsNearEqual(_hostWindowBounds, _workArea)) {
            final fallback = WindowFit.clampBoundsToWorkArea(
              Rect.fromCenter(
                center: _workArea!.center,
                width: math.min(settings.defaultWidth, _workArea!.width),
                height: math.min(settings.defaultHeight, _workArea!.height),
              ),
              _workArea!,
            );
            _windowBounds = fallback;
            _appliedWindowBounds = fallback;
            _scheduleHostWindowBounds(fallback);
          }
          notifyListeners();
        }
      }
    }
  }

  /// 首帧前先拿窗口尺寸当 viewport。
  ///
  /// 否则 [targetDecodeWidth] 会退化到 640 的兜底值，冷启动先解一张小图，
  /// 紧接着 _maybeUpgradeQuality() 又按真实尺寸重解一遍 —— 白干一次解码。
  void _primeViewport() {
    if (!viewport.isEmpty) return;
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isNotEmpty) {
      final view = views.first;
      final dpr = view.devicePixelRatio;
      final size = view.physicalSize;
      if (dpr > 0) devicePixelRatio = dpr;
      if (dpr > 0 && !size.isEmpty) {
        viewport = size / dpr;
        return;
      }
    }
    // 窗口还没上报尺寸（首帧之前）：用配置里的窗口大小估一个
    final b = settings.savedBounds;
    viewport = Size(
      b?.width ?? settings.defaultWidth,
      b?.height ?? settings.defaultHeight,
    );
  }

  Future<void> open(String path) async {
    // 冷启动关键路径：先把要看的那张图塞进列表立即开解，目录扫描并行跑。
    // 原来是 await folder.open() 先把整个目录列完才开始解码，
    // 在几千张图的目录里要多等好几秒才看得到图。
    if (isImageFile(path) && File(path).existsSync()) {
      folder.seedSingle(path);
      final decoding = reload();
      await folder.open(path);
      await decoding;
      _prefetchNeighbors();
      return;
    }
    await folder.open(path);
    await reload();
  }

  void _onFolderChanged() {
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 加载
  // ---------------------------------------------------------------------------
  int get targetDecodeWidth {
    if (mode == ViewMode.originalSize) {
      return settings.maxDecodeDimension;
    }
    final baseW = math.max(viewport.width, _workArea?.width ?? 640.0);
    final vw = math.max(baseW, 640.0) * math.max(1.0, devicePixelRatio);
    return (vw * 1.25).round().clamp(256, settings.maxDecodeDimension);
  }

  Future<void> reload({bool keepTransform = false}) =>
      _reload(keepTransform: keepTransform);

  Future<void> _reload({
    bool keepTransform = false,
    _ClickFlipAnchor? clickFlipAnchor,
  }) async {
    final path = folder.currentPath;
    if (path == null) {
      image = null;
      secondImage = null;
      _syncStageState();
      notifyListeners();
      return;
    }
    final gen = ++_generation;
    cancelSmoothZoom();
    images.cancelPrefetch();
    _exifDebounce?.cancel();
    metadata.cancel();
    exifData = null;
    _exifPath = null;
    loading = true;
    error = null;
    notifyListeners();

    try {
      final img = await images.load(path, targetWidth: targetDecodeWidth);
      if (gen != _generation) return;
      image = img;
      images.pin(path);
      error = null;
      exifData = null;
      _exifPath = null;
      transitionKey++;

      // 双页模式的第二张
      secondImage = null;
      if (mode == ViewMode.doublePage) {
        final second = _secondPagePath();
        if (second != null) {
          try {
            secondImage = await images.load(
              second,
              targetWidth: targetDecodeWidth,
            );
          } catch (_) {}
        }
      }

      _setupAnimation();
      if (!keepTransform) {
        _applyFitForMode(clickFlipAnchor: clickFlipAnchor);
      }
      if (settings.rememberLastFolder) {
        settingsService.update((s) => s.lastImagePath = path, notify: false);
      }
      if (showExif) _loadExif();
    } catch (e) {
      if (gen != _generation) return;
      error = e;
      image = null;
      _syncStageState();
    } finally {
      if (gen == _generation) {
        loading = false;
        notifyListeners();
        _prefetchNeighbors();
      }
    }
  }

  /// 万一当前图被缓存回收了（画面空白），重新解码一次
  bool _recovering = false;
  void ensureImageAlive() {
    final img = image;
    if (img == null || !img.disposed || loading || _recovering) return;
    _recovering = true;
    final path = folder.currentPath;
    if (path != null) images.evict(path);
    reload(keepTransform: true).whenComplete(() => _recovering = false);
  }

  String? _secondPagePath() {
    if (settings.doublePageFirstAlone && folder.index == 0) return null;
    final i = folder.index + 1;
    if (i < 0 || i >= folder.entries.length) return null;
    return folder.entries[i].path;
  }

  int _navDirection = 1;

  void _prefetchNeighbors() {
    if (settings.prefetchCount <= 0) return;
    final list = folder.neighbors(
      settings.prefetchCount,
      direction: _navDirection,
    );
    images.prefetch(list, targetDecodeWidth);
  }

  /// 状态窗里展开 / 收起 EXIF（默认折叠，只在展开时才去读）
  void toggleExif() {
    showExif = !showExif;
    if (showExif) {
      _loadExif();
    } else {
      _exifDebounce?.cancel();
      metadata.cancel();
    }
    notifyListeners();
  }

  Future<void> _loadExif() async {
    final path = folder.currentPath;
    _exifDebounce?.cancel();
    metadata.cancel();
    if (path == null || !showExif || !showStatusPanel) return;
    if (_exifPath != path) exifData = null;
    // Only after navigation settles; never await this in the image-open path.
    final gen = _generation;
    _exifDebounce = Timer(const Duration(milliseconds: 250), () async {
      if (_metadataDisposed ||
          !showStatusPanel ||
          !showExif ||
          gen != _generation ||
          folder.currentPath != path) {
        return;
      }
      final data = await metadata.load(path);
      if (data == null ||
          !showStatusPanel ||
          _metadataDisposed ||
          !showExif ||
          gen != _generation ||
          folder.currentPath != path) {
        return;
      }
      _exifPath = path;
      exifData = data;
      notifyListeners();
    });
  }

  String? _exifPath;
  Timer? _exifDebounce;

  // ---------------------------------------------------------------------------
  // 变换 / 适配
  // ---------------------------------------------------------------------------
  /// EXIF 方向 -> (旋转 90° 次数, 水平翻转)
  static (int, bool) exifTransform(int o) {
    switch (o) {
      case 2:
        return (0, true);
      case 3:
        return (2, false);
      case 4:
        return (2, true);
      case 5:
        return (1, true);
      case 6:
        return (1, false);
      case 7:
        return (3, true);
      case 8:
        return (3, false);
      default:
        return (0, false);
    }
  }

  int get totalQuarter {
    final img = image;
    final e = img == null ? 0 : exifTransform(img.orientation).$1;
    return (e + tr.quarter) % 4;
  }

  bool get totalFlipH {
    final img = image;
    final e = img != null && exifTransform(img.orientation).$2;
    return e != tr.flipH;
  }

  bool get totalFlipV => tr.flipV;

  /// 当前内容尺寸（自然像素，已考虑旋转）
  Size get contentSize {
    final img = image;
    if (img == null) return Size.zero;
    var w = img.naturalWidth.toDouble();
    var h = img.naturalHeight.toDouble();
    if (mode == ViewMode.doublePage && secondImage != null) {
      final s = secondImage!;
      // 一大一小的两页先缩到同一高度，再算并排后的整体尺寸
      final l = doublePageLayout(
        w,
        h,
        s.naturalWidth.toDouble(),
        s.naturalHeight.toDouble(),
        settings.pageGap,
      );
      w = l.width;
      h = l.height;
    }
    return totalQuarter.isOdd ? Size(h, w) : Size(w, h);
  }

  /// 当前实际显示倍率（滚动模式用 stripZoom，其余用 tr.scale）
  double get effectiveScale => mode.isScrollMode ? stripZoom : tr.scale;

  /// 物理像素 1:1 对应的逻辑缩放倍率（高分屏下避免放大模糊）。
  double get originalPixelScale => (1.0 / math.max(1.0, devicePixelRatio))
      .clamp(settings.minZoom, settings.maxZoom);

  /// 相对物理像素 1:1 的显示百分比（物理 1:1 准确显示为 100%）。
  int get displayZoomPercent =>
      (tr.scale * math.max(1.0, devicePixelRatio) * 100).round();

  /// 当前内容缩放后是否超出视口，决定左键拖动走「图内平移」还是「桌面拖窗」。
  bool get canPanImageInside {
    final c = contentSize;
    if (c.isEmpty || viewport.isEmpty) return false;
    const eps = 1.5;
    return c.width * tr.scale > viewport.width + eps ||
        c.height * tr.scale > viewport.height + eps;
  }

  double get _topChromeHeight =>
      settings.titleBarAutoHide ? 0.0 : settings.titleBarHeight;

  double get _bottomChromeHeight =>
      (showFilmstrip && folder.count > 0 && !_settingsModalOpen)
      ? settings.filmstripHeight
      : 0.0;

  double get _chromeHeight => _topChromeHeight + _bottomChromeHeight;

  bool get _canAutoFitWindow =>
      !closing &&
      !isFullscreen &&
      !isMaximized &&
      !overlayModalOpen &&
      _workArea != null &&
      _windowBounds != null;

  bool get _isProgrammaticResizeActive =>
      _applyingWindowBounds ||
      _pendingWindowBounds != null ||
      (_programmaticResizeUntil != null &&
          DateTime.now().isBefore(_programmaticResizeUntil!));

  double _minFitScaleForCurrentContext() {
    final c = contentSize;
    if (c.isEmpty) return settings.minZoom;
    if (_canAutoFitWindow) {
      return WindowFit.computeMinFitScale(
        contentSize: c,
        workArea: _workArea!,
        chromeHeight: _chromeHeight,
      );
    }
    if (viewport.isEmpty) return settings.minZoom;
    return WindowFit.computeMinFitScale(
      contentSize: c,
      workArea: Rect.fromLTWH(0, 0, viewport.width, viewport.height),
      chromeHeight: 0,
    );
  }

  double fitScale(ViewMode m) {
    final c = contentSize;
    if (c.isEmpty || viewport.isEmpty) return originalPixelScale;
    final minFit = _minFitScaleForCurrentContext();
    final effMin = math.max(settings.minZoom, minFit);
    final effMax = math.max(settings.maxZoom, effMin);
    final orig = originalPixelScale;
    final sw = viewport.width / c.width; // 宽度填满
    final sh = viewport.height / c.height; // 高度填满
    final contain = math.min(sw, sh); // 完整显示
    double s;
    switch (m) {
      case ViewMode.originalSize:
        s = orig;
      case ViewMode.fitWidth:
      case ViewMode.comic:
      case ViewMode.longStrip:
        s = settings.upscaleSmallImages ? sw : math.min(sw, orig);
      case ViewMode.fitHeight:
        s = settings.upscaleSmallImages ? sh : math.min(sh, orig);
      case ViewMode.autoFit:
      case ViewMode.doublePage:
      case ViewMode.focusLock:
      case ViewMode.centerLock:
        s = settings.upscaleSmallImages ? contain : math.min(contain, orig);
    }
    return s.clamp(effMin, effMax);
  }

  void applyFitForMode({bool allowWindowResize = true}) =>
      _applyFitForMode(allowWindowResize: allowWindowResize);

  void _applyFitForMode({
    bool allowWindowResize = true,
    _ClickFlipAnchor? clickFlipAnchor,
  }) {
    if (image == null) return;
    cancelSmoothZoom();
    if (allowWindowResize && _canAutoFitWindow && !mode.isScrollMode) {
      final anchorMode = settings.clickPageAnchor;
      final validAnchor =
          clickFlipAnchor != null &&
              anchorMode != ClickPageAnchor.none &&
              clickFlipAnchor.epoch == _clickFlipEpoch
          ? clickFlipAnchor
          : null;
      final prevBounds = _windowBounds!;
      final visualPrevBounds = _appliedWindowBounds ?? prevBounds;
      final referenceBounds =
          validAnchor != null &&
              anchorMode == ClickPageAnchor.windowFollowCursor &&
              _clickFlipHomeCenter != null
          ? Rect.fromCenter(
              center: _clickFlipHomeCenter!,
              width: prevBounds.width,
              height: prevBounds.height,
            )
          : prevBounds;
      final plan = WindowFit.computeForMode(
        mode: mode,
        contentSize: contentSize,
        currentBounds: referenceBounds,
        workArea: _workArea!,
        devicePixelRatio: devicePixelRatio,
        minZoom: settings.minZoom,
        maxZoom: settings.maxZoom,
        upscaleSmallImages: settings.upscaleSmallImages,
        readingDirection: settings.readingDirection,
        chromeHeight: _chromeHeight,
        lockedScale: _lockedScale,
        lockedAnchor: mode == ViewMode.focusLock ? _lockedAnchor : null,
        centerSmallImages: settings.centerSmallImages,
      );
      final topHoverGuard = settings.titleBarAutoHide
          ? settings.titleBarHeight + 14.0
          : 0.0;
      var targetBounds = plan.windowBounds;
      Offset? cursorSnapLocal;
      if (validAnchor != null) {
        switch (anchorMode) {
          case ClickPageAnchor.none:
            break;
          case ClickPageAnchor.windowFollowCursor:
            targetBounds = WindowFit.anchorBoundsToCursor(
              desiredBounds: plan.windowBounds,
              workArea: _workArea!,
              cursorScreenPos: validAnchor.screenPos,
              side: validAnchor.side,
              topReserved: _topChromeHeight,
              bottomReserved: _bottomChromeHeight,
              topHoverGuard: topHoverGuard,
            );
          case ClickPageAnchor.cursorFollowWindow:
            if (!_boundsNearEqual(visualPrevBounds, targetBounds)) {
              cursorSnapLocal = WindowFit.computeCursorSnapTarget(
                targetBounds: targetBounds,
                cursorScreenPos: validAnchor.screenPos,
                side: validAnchor.side,
                topReserved: _topChromeHeight,
                bottomReserved: _bottomChromeHeight,
                topHoverGuard: topHoverGuard,
              );
            }
        }
      }
      tr.scale = plan.scale;
      tr.offset = plan.offset;
      if (mode == ViewMode.focusLock) {
        _lockedScale = plan.scale;
        _lockedAnchor ??= const Offset(0.5, 0.5);
      } else if (mode == ViewMode.centerLock) {
        _lockedScale = plan.scale;
      }
      _scheduleWindowBounds(
        targetBounds,
        cursorSnapLocal: cursorSnapLocal,
        cursorSnapEpoch: validAnchor?.epoch,
      );
      _bump();
      notifyListeners();
      return;
    }

    if (allowWindowResize &&
        !mode.isScrollMode &&
        !isFullscreen &&
        !isMaximized &&
        !overlayModalOpen &&
        (_workArea == null || _windowBounds == null)) {
      _needsWindowFitOnMetrics = true;
    }

    if (viewport.isEmpty) return;
    switch (mode) {
      case ViewMode.focusLock:
        if (_lockedScale == null || _lockedAnchor == null) {
          tr.scale = fitScale(mode);
          _centerContent();
          _captureLock();
        } else {
          _applyLockedView();
        }
      case ViewMode.centerLock:
        // 中心锁定：只记缩放率，始终以图片中心对准视口中心
        _applyLockedView(anchor: const Offset(0.5, 0.5));
        _lockedScale = tr.scale;
      case ViewMode.comic:
      case ViewMode.longStrip:
        tr.scale = fitScale(mode);
        tr.offset = Offset.zero;
      case ViewMode.autoFit:
      case ViewMode.fitWidth:
      case ViewMode.fitHeight:
      case ViewMode.doublePage:
      case ViewMode.originalSize:
        tr.scale = fitScale(mode);
        _centerContent();
    }
    clampOffset();
    _syncStageState();
    _bump();
    notifyListeners();
  }

  void _centerContent() {
    final c = contentSize * tr.scale;
    tr.offset = Offset(
      (viewport.width - c.width) / 2,
      (viewport.height - c.height) / 2,
    );
    // 溢出的那一边从起始处开始看（宽度优先从顶部，高度优先从左边／日漫从右边）
    if (mode == ViewMode.fitWidth && c.height > viewport.height) {
      tr.offset = Offset(tr.offset.dx, 0);
    }
    if (mode == ViewMode.fitHeight && c.width > viewport.width) {
      final dx = settings.readingDirection == ReadingDirection.rtl
          ? viewport.width - c.width
          : 0.0;
      tr.offset = Offset(dx, tr.offset.dy);
    }
  }

  /// 记下当前画面：缩放率 + 视口中心对应的内容点（归一化）
  void _captureLock() {
    final c = contentSize;
    _lockedScale = tr.scale;
    if (c.isEmpty || viewport.isEmpty || tr.scale <= 0) return;
    final p = (viewport.center(Offset.zero) - tr.offset) / tr.scale;
    _lockedAnchor = Offset(p.dx / c.width, p.dy / c.height);
  }

  /// 还原锁定的画面。anchor 为空时用记下的锚点，默认图片中心。
  void _applyLockedView({Offset? anchor}) {
    final c = contentSize;
    final effMin = math.max(settings.minZoom, _minFitScaleForCurrentContext());
    final effMax = math.max(settings.maxZoom, effMin);
    tr.scale = (_lockedScale ?? fitScale(mode)).clamp(effMin, effMax);
    if (c.isEmpty || viewport.isEmpty) return;
    final a = anchor ?? _lockedAnchor ?? const Offset(0.5, 0.5);
    tr.offset =
        viewport.center(Offset.zero) -
        Offset(a.dx * c.width, a.dy * c.height) * tr.scale;
  }

  void clampOffset() {
    final c = contentSize * tr.scale;
    double dx = tr.offset.dx, dy = tr.offset.dy;
    if (c.width <= viewport.width) {
      if (settings.centerSmallImages) dx = (viewport.width - c.width) / 2;
    } else {
      dx = dx.clamp(viewport.width - c.width, 0);
    }
    if (c.height <= viewport.height) {
      if (settings.centerSmallImages) dy = (viewport.height - c.height) / 2;
    } else {
      dy = dy.clamp(viewport.height - c.height, 0);
    }
    tr.offset = Offset(dx, dy);
  }

  ({double min, double max}) get zoomScaleLimits {
    final effMin = math.max(settings.minZoom, _minFitScaleForCurrentContext());
    final effMax = math.max(settings.maxZoom, effMin);
    return (min: effMin, max: effMax);
  }

  /// 打断并清理当前平滑缩放动画与挂起的窗口收口定时器。
  void cancelSmoothZoom() {
    _zoomSettleTimer?.cancel();
    _zoomSettleTimer = null;
    _zoomSessionActive = false;
    _zoomSessionEpoch++;
    _clearPendingOriginShift();
    onCancelSmoothZoom?.call();
    onCancelStripSmoothZoom?.call();
  }

  /// 准备平滑缩放会话：小窗贴图模式下按需一次预扩透明窗口至工作区，避免缩放帧中反复 resize。
  void prepareSmoothZoomWindow(Offset focal, double targetScale) {
    _resetClickFlipSession();
    _zoomSettleTimer?.cancel();
    _zoomSettleTimer = null;
    if (!_canAutoFitWindow || mode.isScrollMode) return;
    final c = contentSize;
    if (c.isEmpty) return;
    if (isStageMode) {
      _zoomSessionActive = true;
      return;
    }
    _zoomSessionActive = true;
    final currentBounds = _appliedWindowBounds ?? _windowBounds!;
    final finalPlan = WindowFit.computeForZoom(
      contentSize: c,
      currentBounds: currentBounds,
      workArea: _workArea!,
      oldScale: tr.scale,
      oldOffset: tr.offset,
      focal: focal,
      targetScale: targetScale,
      minZoom: settings.minZoom,
      maxZoom: settings.maxZoom,
      topReserved: _topChromeHeight,
      bottomReserved: _bottomChromeHeight,
      centerSmallImages: settings.centerSmallImages,
    );
    final expanded = WindowFit.computeExpandedZoomBounds(
      currentBounds: currentBounds,
      targetBounds: finalPlan.windowBounds,
      workArea: _workArea!,
    );
    if (!_boundsNearEqual(expanded, _windowBounds)) {
      _scheduleWindowBounds(expanded, compensateZoomOrigin: true);
    }
  }

  /// 滚动模式（漫画 / 长图）缩放前按需一次性预扩窗口至工作区，避免连续滚轮反复 resize。
  void prepareStripSmoothZoomWindow(Size targetStripContentSize) {
    if (!_canAutoFitWindow ||
        !mode.isScrollMode ||
        targetStripContentSize.isEmpty) {
      return;
    }
    if (isStageMode) {
      _zoomSessionActive = true;
      final currentBounds = _appliedWindowBounds ?? _windowBounds!;
      final desired = WindowFit.computeBoundsForStrip(
        stripContentSize: targetStripContentSize,
        currentBounds: currentBounds,
        workArea: _workArea!,
        chromeHeight: _chromeHeight,
      );
      if (!_boundsNearEqual(desired, _windowBounds)) {
        _applyStageBounds(
          desired,
          compensateZoomOrigin: true,
          stripOrigin: true,
        );
      }
      return;
    }
    _zoomSessionActive = true;
    final currentBounds = _appliedWindowBounds ?? _windowBounds!;
    final desired = WindowFit.computeBoundsForStrip(
      stripContentSize: targetStripContentSize,
      currentBounds: currentBounds,
      workArea: _workArea!,
      chromeHeight: _chromeHeight,
    );
    final expanded = WindowFit.computeExpandedZoomBounds(
      currentBounds: currentBounds,
      targetBounds: desired,
      workArea: _workArea!,
    );
    if (!_boundsNearEqual(expanded, _windowBounds)) {
      _scheduleWindowBounds(
        expanded,
        compensateZoomOrigin: true,
        stripOrigin: true,
      );
    }
  }

  /// 滚动模式平滑缩放停手后，一次静默收口贴合最终条带尺寸。
  void settleStripSmoothZoomWindow(Size finalStripContentSize) {
    _zoomSessionActive = false;
    if (!_canAutoFitWindow ||
        !mode.isScrollMode ||
        finalStripContentSize.isEmpty) {
      return;
    }
    final currentBounds = _appliedWindowBounds ?? _windowBounds!;
    final target = WindowFit.computeBoundsForStrip(
      stripContentSize: finalStripContentSize,
      currentBounds: currentBounds,
      workArea: _workArea!,
      chromeHeight: _chromeHeight,
    );
    if (isStageMode) {
      if (!_boundsNearEqual(target, _windowBounds)) {
        _applyStageBounds(
          target,
          compensateZoomOrigin: true,
          stripOrigin: true,
        );
      }
      return;
    }
    if (_boundsNearEqual(target, _appliedWindowBounds)) {
      _windowBounds = target;
      return;
    }
    _scheduleWindowBounds(
      target,
      compensateZoomOrigin: true,
      stripOrigin: true,
    );
  }

  /// 推进一帧平滑缩放（仅递增 transformTick，不触发整棵 widget 树重建或窗口 resize）。
  void stepSmoothZoom(Offset focal, double nextScale) {
    final c = contentSize;
    if (c.isEmpty) return;
    final limits = zoomScaleLimits;
    final ns = nextScale.clamp(limits.min, limits.max);
    if ((ns - tr.scale).abs() < 1e-9) return;
    if (isStageMode && _canAutoFitWindow && !mode.isScrollMode) {
      final currentBounds = _windowBounds!;
      final plan = WindowFit.computeForZoom(
        contentSize: c,
        currentBounds: currentBounds,
        workArea: _workArea!,
        oldScale: tr.scale,
        oldOffset: tr.offset,
        focal: focal,
        targetScale: ns,
        minZoom: settings.minZoom,
        maxZoom: settings.maxZoom,
        topReserved: _topChromeHeight,
        bottomReserved: _bottomChromeHeight,
        centerSmallImages: settings.centerSmallImages,
      );
      final originDelta = currentBounds.topLeft - plan.windowBounds.topLeft;
      tr.scale = plan.scale;
      tr.offset = plan.offset;
      _applyStageBounds(plan.windowBounds);
      if (originDelta != Offset.zero) {
        onWindowOriginShifted?.call(originDelta);
      }
      _rememberLock();
      markInteracting();
      _bump();
      return;
    }
    tr.offset = focal - (focal - tr.offset) * (ns / tr.scale);
    tr.scale = ns;
    if (_zoomSessionActive && _canAutoFitWindow && !mode.isScrollMode) {
      _clampOffsetForSmoothZoom();
    } else {
      clampOffset();
    }
    _rememberLock();
    markInteracting();
    _bump();
  }

  /// 平滑缩放动画收敛后延迟防抖，随后将透明窗口静默收口贴紧最终图片。
  void scheduleSmoothZoomSettle({
    Duration delay = const Duration(milliseconds: 500),
  }) {
    _zoomSettleTimer?.cancel();
    if (!_zoomSessionActive) return;
    if (isStageMode) {
      _zoomSessionActive = false;
      _syncNativeStageRegion();
      return;
    }
    _zoomSettleTimer = Timer(delay, settleSmoothZoomNow);
  }

  /// 立即将透明窗口收口至精确贴合当前图片的矩形，并同步补偿坐标消除跳动。
  void settleSmoothZoomNow() {
    _zoomSettleTimer?.cancel();
    _zoomSettleTimer = null;
    if (!_zoomSessionActive) return;
    _zoomSessionActive = false;
    if (isStageMode) {
      _syncNativeStageRegion();
      return;
    }
    if (!_canAutoFitWindow || mode.isScrollMode || image == null) {
      clampOffset();
      _rememberLock();
      _bump();
      return;
    }
    final c = contentSize;
    if (c.isEmpty) return;
    final currentBounds = _appliedWindowBounds ?? _windowBounds!;
    final anchor = viewport.isEmpty
        ? Offset(
            currentBounds.width / 2,
            math.max(1.0, currentBounds.height - _chromeHeight) / 2,
          )
        : viewport.center(Offset.zero);
    final tight = WindowFit.computeForZoom(
      contentSize: c,
      currentBounds: currentBounds,
      workArea: _workArea!,
      oldScale: tr.scale,
      oldOffset: tr.offset,
      focal: anchor,
      targetScale: tr.scale,
      minZoom: settings.minZoom,
      maxZoom: settings.maxZoom,
      topReserved: _topChromeHeight,
      bottomReserved: _bottomChromeHeight,
      centerSmallImages: settings.centerSmallImages,
    );
    if (_boundsNearEqual(tight.windowBounds, _appliedWindowBounds)) {
      _windowBounds = tight.windowBounds;
      tr.offset = WindowFit.clampOffsetForViewport(
        tr.offset,
        c * tr.scale,
        tight.viewportSize,
        centerSmallImages: settings.centerSmallImages,
      );
      _rememberLock();
      _bump();
      return;
    }
    _scheduleWindowBounds(tight.windowBounds, compensateZoomOrigin: true);
  }

  void _clampOffsetForSmoothZoom() {
    final c = contentSize * tr.scale;
    final applied = _appliedWindowBounds ?? _windowBounds;
    final target = _windowBounds ?? applied;
    if (applied == null || target == null) {
      final vp = viewport;
      if (vp.isEmpty) return;
      double dx = tr.offset.dx, dy = tr.offset.dy;
      if (c.width > vp.width) {
        dx = dx.clamp(vp.width - c.width, 0.0);
      } else {
        dx = dx.clamp(0.0, vp.width - c.width);
      }
      if (c.height > vp.height) {
        dy = dy.clamp(vp.height - c.height, 0.0);
      } else {
        dy = dy.clamp(0.0, vp.height - c.height);
      }
      tr.offset = Offset(dx, dy);
      return;
    }
    // 将目标预扩窗口映射到当前窗口坐标系，避免预扩生效前旧小窗边缘反扯画面。
    final minX = target.left - applied.left;
    final maxX = target.right - applied.left;
    final minY = target.top - applied.top;
    final maxY = math.max(
      minY + 1.0,
      target.bottom - applied.top - _chromeHeight,
    );
    final vpW = math.max(1.0, maxX - minX);
    final vpH = math.max(1.0, maxY - minY);
    double dx = tr.offset.dx, dy = tr.offset.dy;
    if (c.width > vpW) {
      dx = dx.clamp(maxX - c.width, minX);
    } else {
      dx = dx.clamp(minX, maxX - c.width);
    }
    if (c.height > vpH) {
      dy = dy.clamp(maxY - c.height, minY);
    } else {
      dy = dy.clamp(minY, maxY - c.height);
    }
    tr.offset = Offset(dx, dy);
  }

  void zoomAt(Offset focal, double factor, {bool notify = true}) {
    final c = contentSize;
    if (c.isEmpty) return;
    final targetScale = tr.scale * factor;

    if (_canAutoFitWindow && !mode.isScrollMode) {
      final currentBounds = _appliedWindowBounds ?? _windowBounds!;
      final plan = WindowFit.computeForZoom(
        contentSize: c,
        currentBounds: currentBounds,
        workArea: _workArea!,
        oldScale: tr.scale,
        oldOffset: tr.offset,
        focal: focal,
        targetScale: targetScale,
        minZoom: settings.minZoom,
        maxZoom: settings.maxZoom,
        topReserved: _topChromeHeight,
        bottomReserved: _bottomChromeHeight,
        centerSmallImages: settings.centerSmallImages,
      );
      final sameScale = (plan.scale - tr.scale).abs() < 1e-9;
      final sameBounds = _boundsNearEqual(plan.windowBounds, currentBounds);
      if (sameScale &&
          sameBounds &&
          (plan.offset - tr.offset).distance < 1e-6) {
        return;
      }
      if (sameBounds) {
        tr.scale = plan.scale;
        tr.offset = plan.offset;
        _rememberLock();
        markInteracting();
        if (notify) _bump();
        return;
      }
      if (isStageMode) {
        tr.scale = plan.scale;
        tr.offset = plan.offset;
        _applyStageBounds(plan.windowBounds);
        _rememberLock();
        markInteracting();
        if (notify) _bump();
        return;
      }
      // 先在当前窗口坐标系按焦点缩放，待新窗口尺寸到达同帧时再同步平移原点，
      // 消除旧窗口先按新坐标画 1 帧导致的错位跳闪。
      final safeOld = tr.scale > 0 ? tr.scale : 1.0;
      tr.offset = focal - (focal - tr.offset) * (plan.scale / safeOld);
      tr.scale = plan.scale;
      _rememberLock();
      markInteracting();
      _scheduleWindowBounds(plan.windowBounds, compensateZoomOrigin: true);
      if (notify) _bump();
      return;
    }

    final effMin = math.max(settings.minZoom, _minFitScaleForCurrentContext());
    final effMax = math.max(settings.maxZoom, effMin);
    final ns = targetScale.clamp(effMin, effMax);
    if (ns == tr.scale) return;
    tr.offset = focal - (focal - tr.offset) * (ns / tr.scale);
    tr.scale = ns;
    clampOffset();
    _rememberLock();
    markInteracting();
    if (notify) _bump();
  }

  void zoomBy(double factor) => zoomAt(viewport.center(Offset.zero), factor);

  void panBy(Offset delta, {bool notify = true}) {
    tr.offset += delta;
    clampOffset();
    _rememberLock();
    if (notify) _bump();
  }

  void setZoom(double scale, {Offset? focal}) {
    _resetClickFlipSession();
    final f = focal ?? viewport.center(Offset.zero);
    zoomAt(f, scale / tr.scale);
  }

  void _rememberLock() {
    if (mode == ViewMode.focusLock) {
      _captureLock();
    } else if (mode == ViewMode.centerLock) {
      _lockedScale = tr.scale;
    }
  }

  /// 滚动模式（漫画 / 长图）的缩放。
  /// [focal] 是相对滚动视口左上角的坐标（默认视口中心），
  /// 缩放后会把该点下的内容拉回原位，画面不会乱跑。
  void setStripZoom(double z, {Offset? focal, bool cancelWheelPan = true}) {
    if (cancelWheelPan) {
      stripWheelPan?.call(Offset.zero); // Cancel pending wheel motion.
    }
    if (!stripTransform.zoomAt(z, focal ?? viewport.center(Offset.zero))) {
      return;
    }
    markInteracting();
    showToast(lt("宽度 {0}%", [(stripZoom * 100).round()]));
    _bump();
  }

  /// 漫画模式滚到新的一页：只同步“当前页”的展示信息。
  /// 不能走 reload()：重解会换 bucket、pin 会把其他可见页的缓存捣掉，画面会闪。
  void syncStripCurrent() {
    final path = folder.currentPath;
    if (path == null) return;
    final cached = images.cached(path);
    if (cached != null && !cached.disposed) {
      image = cached;
      error = null;
      _setupAnimation();
    }
    if (showExif) _loadExif();
    notifyListeners();
  }

  void markInteracting() {
    interacting = true;
    _qualityTimer?.cancel();
    _qualityTimer = Timer(
      Duration(milliseconds: settings.highQualityDelayMs),
      () {
        interacting = false;
        notifyListeners();
        _maybeUpgradeQuality();
      },
    );
  }

  /// 放大超过已解码分辨率时，后台重解码更清晰的版本
  Future<void> _maybeUpgradeQuality() async {
    if (!settings.progressiveQuality) return;
    final img = image;
    final path = folder.currentPath;
    if (img == null || path == null) return;
    final shownWidth = mode.isScrollMode
        ? viewport.width * stripZoom
        : contentSize.width * tr.scale;
    final neededPx = (shownWidth * devicePixelRatio).round();
    if (neededPx <= img.decodedWidth * 1.2) return;
    final want = math.min(neededPx, settings.maxDecodeDimension);
    // 矢量图（SVG）没有「原尺寸」上限，一直可以栅格得更清晰
    if (!img.vector && img.decodedWidth >= img.naturalWidth) return;
    final gen = _generation;
    try {
      final better = await images.load(path, targetWidth: want);
      if (gen == _generation && better.decodedWidth > img.decodedWidth) {
        image = better;
        images.pin(path);
        notifyListeners();
      }
    } catch (_) {}
  }

  /// 设置被改动（包括独立设置窗口改完写盘后热加载）时同步运行时状态
  void onSettingsChanged() {
    if (closing) return;
    // ffmpeg 路径 / isolate 池配置可能是在独立设置窗口里改的，这里跟上
    images.applySettings();
    final statusChanged = showStatusPanel != settings.showStatusPanel;
    showStatusPanel = settings.showStatusPanel;
    if (statusChanged) _loadExif();
    showFilmstrip = settings.showFilmstrip;
    if (alwaysOnTop != settings.alwaysOnTop) {
      alwaysOnTop = settings.alwaysOnTop;
      windowManager.setAlwaysOnTop(alwaysOnTop);
    }
    if (image != null) applyFitForMode();
  }

  /// 在 LayoutBuilder 拿到窗口新尺寸的同一帧内同步消费原点补偿，
  /// 确保新窗口首帧绘制就落在屏幕原位，彻底消除扩窗 / 收口错帧跳闪。
  void syncViewportBeforeBuild(Size size, double dpr) {
    if (size.isEmpty) return;
    final dprChanged = (dpr - devicePixelRatio).abs() > 1e-6;
    if (dprChanged) return;
    _applyPendingOriginShift(layoutViewport: size);
  }

  void setViewport(Size size, double dpr) {
    final dprChanged = (dpr - devicePixelRatio).abs() > 1e-6;
    final changed = size != viewport || dprChanged;
    viewport = size;
    devicePixelRatio = dpr;
    if (!changed || image == null) return;
    if (isStageMode && !dprChanged) {
      return;
    }
    if (_zoomSessionActive && !dprChanged) {
      return;
    }
    if (_isProgrammaticResizeActive && !dprChanged) {
      if (!mode.isScrollMode) {
        clampOffset();
        _bump();
      }
      return;
    }
    // 用户手动拖拽窗口边框或 DPI 变化时，按新视口重新适配，不强行弹回窗口大小。
    applyFitForMode(allowWindowResize: false);
  }

  /// 滚动模式（漫画 / 长图）在条带总内容尺寸就绪或缩放时，按内容贴合窗口。
  void syncStripContentSize(Size stripContentSize) {
    if (!_canAutoFitWindow || !mode.isScrollMode || stripContentSize.isEmpty) {
      return;
    }
    final target = WindowFit.computeBoundsForStrip(
      stripContentSize: stripContentSize,
      currentBounds: _windowBounds!,
      workArea: _workArea!,
      chromeHeight: _chromeHeight,
    );
    _scheduleWindowBounds(target);
  }

  /// 同步内嵌设置面板的打开状态，小图窗口自动临时扩展至可读尺寸，关闭后还原贴合。
  void setSettingsModalOpen(bool open) {
    if (_settingsModalOpen == open) return;
    _settingsModalOpen = open;
    _syncOverlayWindowSize();
  }

  void setContextMenuOpen(bool open) {
    if (_contextMenuOpen == open) return;
    _contextMenuOpen = open;
    _syncNativeStageRegion();
  }

  void setDialogOpen(bool open) {
    if (_dialogOpen == open) return;
    _dialogOpen = open;
    _syncNativeStageRegion();
  }

  void setFileDragging(bool dragging) {
    if (_fileDragging == dragging) return;
    _fileDragging = dragging;
    _syncNativeStageRegion();
  }

  void setStagePointerCaptured(bool captured) {
    if (_stagePointerCaptured == captured) return;
    _stagePointerCaptured = captured;
    _syncNativeStageRegion();
  }

  void beginStageDrag() {
    if (!isStageMode) return;
    _resetClickFlipSession();
    _stageDragging = true;
    _syncNativeStageRegion();
  }

  void dragStageTo(Rect startBounds, Offset delta, {Offset? cursorInHost}) {
    if (!isStageMode || _workArea == null) return;
    final next = WindowFit.clampBoundsForFreeDrag(
      startBounds.shift(delta),
      _workArea!,
    );
    _applyStageBounds(next, syncViewport: false);
    if (cursorInHost != null && _hostWindowBounds != null) {
      final screenPt = _hostWindowBounds!.topLeft + cursorInHost;
      if (!_workArea!.inflate(2).contains(screenPt)) {
        unawaited(_maybeTransferStageToDisplay(screenPt, startBounds.size));
      }
    }
  }

  /// 常驻舞台模式下统一拖拽图片：未超视口轴直接移窗并允许超出桌面，
  /// 超视口轴先图内平移，触碰边缘后无缝推动窗口超出桌面。
  ({bool windowMoved, bool imagePanned}) dragImageInStage(
    Offset delta, {
    Offset? cursorInHost,
  }) {
    if (!isStageMode || _workArea == null || _windowBounds == null) {
      return (windowMoved: false, imagePanned: false);
    }
    final vp = viewport.isEmpty
        ? Size(
            _windowBounds!.width,
            math.max(1.0, _windowBounds!.height - _chromeHeight),
          )
        : viewport;
    final res = WindowFit.computeFreeDragStep(
      currentBounds: _windowBounds!,
      workArea: _workArea!,
      viewportSize: vp,
      scaledSize: contentSize * tr.scale,
      currentOffset: tr.offset,
      delta: delta,
    );
    if (res.imagePanned) {
      tr.offset = res.offset;
      _rememberLock();
      markInteracting();
      _bump();
    }
    if (res.windowMoved) {
      _applyStageBounds(res.windowBounds, syncViewport: false);
    }
    if (cursorInHost != null && _hostWindowBounds != null) {
      final screenPt = _hostWindowBounds!.topLeft + cursorInHost;
      if (!_workArea!.inflate(2).contains(screenPt)) {
        unawaited(_maybeTransferStageToDisplay(screenPt, _windowBounds!.size));
      }
    }
    return (windowMoved: res.windowMoved, imagePanned: res.imagePanned);
  }

  void endStageDrag() {
    if (!_stageDragging) return;
    _stageDragging = false;
    _syncNativeStageRegion();
    unawaited(persistBounds());
  }

  Future<void> _maybeTransferStageToDisplay(
    Offset screenPt,
    Size stageSize,
  ) async {
    if (_switchingDisplay || !isStageMode) return;
    _switchingDisplay = true;
    try {
      final displays = await ScreenRetriever.instance.getAllDisplays();
      for (final d in displays) {
        final pos = d.visiblePosition ?? Offset.zero;
        final size = d.visibleSize ?? d.size;
        final rect = Rect.fromLTWH(pos.dx, pos.dy, size.width, size.height);
        if (rect.contains(screenPt) && !_boundsNearEqual(rect, _workArea)) {
          _workArea = rect;
          final nextStage = WindowFit.clampBoundsToWorkArea(
            Rect.fromCenter(
              center: screenPt,
              width: stageSize.width,
              height: stageSize.height,
            ),
            rect,
          );
          _hostWindowBounds = rect;
          _stageDisplayTransferEpoch++;
          _scheduleHostWindowBounds(rect);
          _applyStageBounds(nextStage, syncViewport: false);
          return;
        }
      }
    } catch (_) {
    } finally {
      _switchingDisplay = false;
    }
  }

  void _syncOverlayWindowSize() {
    if (closing || isFullscreen || isMaximized) return;
    if (overlayModalOpen) {
      _resetClickFlipSession();
      if (_overlayExpanded) return;
      final cur = _windowBounds;
      final area = _workArea;
      if (cur == null || area == null) return;
      if (cur.width < kMinOverlayWindowSize.width - 1 ||
          cur.height < kMinOverlayWindowSize.height - 1 ||
          !WindowFit.isBoundsWithinWorkArea(cur, area)) {
        _boundsBeforeOverlay = cur;
        _overlayExpanded = true;
        final expanded = WindowFit.computeOverlayExpandedBounds(
          currentBounds: cur,
          workArea: area,
        );
        _scheduleWindowBounds(expanded);
      }
      return;
    }
    final wasExpanded = _overlayExpanded;
    final prev = _boundsBeforeOverlay;
    _overlayExpanded = false;
    _boundsBeforeOverlay = null;
    if (image != null) {
      applyFitForMode();
    } else if (wasExpanded && prev != null) {
      _scheduleWindowBounds(prev);
    }
  }

  /// 刷新当前窗口矩形与所在显示器可用工作区。
  Future<void> refreshWindowMetrics({bool fitIfReady = false}) async {
    if (closing) return;
    try {
      final full = await windowManager.isFullScreen();
      final max = await windowManager.isMaximized();
      isFullscreen = full;
      isMaximized = max;
      final bounds = await windowManager.getBounds();
      final area = await _queryWorkAreaFor(bounds);
      if (area != null && !area.isEmpty) {
        _workArea = area;
      }
      if (!full && !max && !bounds.isEmpty) {
        _hostWindowBounds = bounds;
        final hostCoversWorkArea =
            PlatformOps.supportsNativeStageWindow &&
            _workArea != null &&
            _boundsNearEqual(bounds, _workArea);
        if (hostCoversWorkArea) {
          if (_windowBounds == null) {
            final saved = settings.startupPlacement == StartupPlacement.remember
                ? settings.savedBounds
                : null;
            final base = saved != null && _workArea!.contains(saved.center)
                ? saved
                : Rect.fromCenter(
                    center: _workArea!.center,
                    width: math.min(settings.defaultWidth, _workArea!.width),
                    height: math.min(settings.defaultHeight, _workArea!.height),
                  );
            _windowBounds = WindowFit.clampBoundsToWorkArea(base, _workArea!);
            _appliedWindowBounds = _windowBounds;
          }
        } else {
          _windowBounds = bounds;
          _appliedWindowBounds = bounds;
        }
      }
    } catch (_) {
      return;
    }
    _syncStageState();
    final shouldFit = fitIfReady || _needsWindowFitOnMetrics;
    _needsWindowFitOnMetrics = false;
    if (shouldFit && image != null && _canAutoFitWindow && !mode.isScrollMode) {
      applyFitForMode();
    }
  }

  Future<Rect?> _queryWorkAreaFor(Rect bounds) async {
    try {
      final displays = await ScreenRetriever.instance.getAllDisplays();
      if (displays.isNotEmpty) {
        final center = bounds.center;
        Display? best;
        var bestDist = double.infinity;
        for (final d in displays) {
          final pos = d.visiblePosition ?? Offset.zero;
          final size = d.visibleSize ?? d.size;
          final rect = Rect.fromLTWH(pos.dx, pos.dy, size.width, size.height);
          if (rect.contains(center)) return rect;
          final dist = (rect.center - center).distance;
          if (dist < bestDist) {
            bestDist = dist;
            best = d;
          }
        }
        if (best != null) {
          final pos = best.visiblePosition ?? Offset.zero;
          final size = best.visibleSize ?? best.size;
          return Rect.fromLTWH(pos.dx, pos.dy, size.width, size.height);
        }
      }
      final primary = await ScreenRetriever.instance.getPrimaryDisplay();
      final pos = primary.visiblePosition ?? Offset.zero;
      final size = primary.visibleSize ?? primary.size;
      return Rect.fromLTWH(pos.dx, pos.dy, size.width, size.height);
    } catch (_) {
      return null;
    }
  }

  /// 窗口被用户手动移动或缩放时刷新缓存的边界与显示器工作区。
  Future<void> onWindowBoundsChanged() async {
    if (_isProgrammaticResizeActive) return;
    _resetClickFlipSession();
    await refreshWindowMetrics();
    await persistBounds();
  }

  void syncMaximized(bool maximized) {
    if (isMaximized == maximized) return;
    _resetClickFlipSession();
    isMaximized = maximized;
    _syncStageState();
    if (!maximized) {
      unawaited(refreshWindowMetrics(fitIfReady: true));
    }
  }

  Rect? _computeStageLocalRect() {
    if (!isStageMode) return null;
    final stage = _windowBounds;
    final host = _hostWindowBounds ?? _workArea;
    if (stage == null || host == null) return null;
    return stage.shift(-host.topLeft);
  }

  void _syncStageState() {
    if (!isStageMode) {
      if (stageRectNotifier.value != null) {
        stageRectNotifier.value = null;
      }
      _syncNativeStageRegion();
      return;
    }
    _ensureHostWindowCoversWorkArea();
    final local = _computeStageLocalRect();
    if (stageRectNotifier.value != local) {
      stageRectNotifier.value = local;
    }
    _syncNativeStageRegion();
  }

  void _syncNativeStageRegion() {
    if (!PlatformOps.supportsNativeStageWindow) return;
    final active = isStageMode;
    unawaited(
      PlatformOps.setStageInputRegion(
        enabled: active,
        captureAll: active && _stageCaptureAll,
        rect: active ? _computeStageLocalRect() : null,
      ),
    );
  }

  void _ensureHostWindowCoversWorkArea() {
    final area = _workArea;
    if (area == null || area.isEmpty) return;
    if (_boundsNearEqual(_hostWindowBounds, area)) return;
    _hostWindowBounds = area;
    _scheduleHostWindowBounds(area);
  }

  void _scheduleHostWindowBounds(Rect hostTarget) {
    _zoomSessionEpoch++;
    _clearPendingOriginShift();
    _pendingWindowBounds = hostTarget;
    _pendingBoundsCompensateOrigin = false;
    _pendingBoundsStripOrigin = false;
    _pendingBoundsZoomEpoch = _zoomSessionEpoch;
    _pendingCursorSnapLocal = null;
    _pendingCursorSnapBounds = null;
    _pendingCursorSnapEpoch = 0;
    _programmaticResizeUntil = DateTime.now().add(
      const Duration(milliseconds: 450),
    );
    if (!_applyingWindowBounds) {
      unawaited(_drainWindowBoundsQueue());
    }
  }

  void _applyStageBounds(
    Rect target, {
    bool compensateZoomOrigin = false,
    bool stripOrigin = false,
    bool syncViewport = true,
    Offset? cursorSnapLocal,
    int? cursorSnapEpoch,
  }) {
    final prev = _windowBounds;
    _ensureHostWindowCoversWorkArea();
    _windowBounds = target;
    _appliedWindowBounds = target;
    if (syncViewport) {
      viewport = Size(
        target.width,
        math.max(1.0, target.height - _chromeHeight),
      );
    }
    if (compensateZoomOrigin && prev != null) {
      final originDelta = prev.topLeft - target.topLeft;
      if (originDelta != Offset.zero) {
        if (stripOrigin) {
          stripTransform.offset += originDelta;
          onStripWindowOriginShifted?.call(originDelta);
        } else {
          tr.offset += originDelta;
          onWindowOriginShifted?.call(originDelta);
        }
      }
    }
    stageRectNotifier.value = _computeStageLocalRect();
    _syncNativeStageRegion();
    if (cursorSnapLocal != null &&
        cursorSnapEpoch != null &&
        cursorSnapEpoch == _clickFlipEpoch &&
        !overlayModalOpen &&
        settings.clickPageAnchor == ClickPageAnchor.cursorFollowWindow) {
      final hostOrigin = (_hostWindowBounds ?? _workArea)!.topLeft;
      final hostLocal = target.topLeft + cursorSnapLocal - hostOrigin;
      unawaited(_snapCursorInStage(hostLocal, target, cursorSnapEpoch));
    }
  }

  Future<void> _snapCursorInStage(
    Offset hostLocal,
    Rect targetBounds,
    int snapEpoch,
  ) async {
    final moved = await PlatformOps.moveCursorToWindowLocal(hostLocal);
    if (moved && snapEpoch == _clickFlipEpoch) {
      final hostOrigin = (_hostWindowBounds ?? _workArea)?.topLeft;
      if (hostOrigin != null) {
        _lastClickFlipScreenPos = hostOrigin + hostLocal;
      } else {
        _lastClickFlipScreenPos = targetBounds.topLeft + hostLocal;
      }
    }
  }

  bool _boundsNearEqual(Rect? a, Rect? b) {
    if (a == null || b == null) return false;
    return (a.left - b.left).abs() < 0.5 &&
        (a.top - b.top).abs() < 0.5 &&
        (a.width - b.width).abs() < 0.5 &&
        (a.height - b.height).abs() < 0.5;
  }

  void _clearPendingOriginShift() {
    _pendingOriginFrom = null;
    _pendingOriginTo = null;
    _pendingOriginClamp = false;
    _pendingOriginStrip = false;
  }

  void _applyPendingOriginShift({Size? layoutViewport, bool force = false}) {
    final from = _pendingOriginFrom;
    final to = _pendingOriginTo;
    if (from == null || to == null) return;
    if (_pendingOriginEpoch != _zoomSessionEpoch || image == null) {
      _clearPendingOriginShift();
      return;
    }
    final expectedVp = Size(to.width, math.max(1.0, to.height - _chromeHeight));
    if (!force) {
      if (layoutViewport == null) return;
      final prevVp = Size(
        from.width,
        math.max(1.0, from.height - _chromeHeight),
      );
      final distToNew =
          (layoutViewport.width - expectedVp.width).abs() +
          (layoutViewport.height - expectedVp.height).abs();
      final distToOld =
          (layoutViewport.width - prevVp.width).abs() +
          (layoutViewport.height - prevVp.height).abs();
      if (distToNew > 4.0 || distToNew >= distToOld) return;
    }
    final originDelta = from.topLeft - to.topLeft;
    final shouldClamp = _pendingOriginClamp && !_zoomSessionActive;
    final isStrip = _pendingOriginStrip;
    _clearPendingOriginShift();
    _appliedWindowBounds = to;
    if (layoutViewport != null) {
      viewport = layoutViewport;
    }
    if (isStrip) {
      if (originDelta != Offset.zero) {
        stripTransform.offset += originDelta;
        onStripWindowOriginShifted?.call(originDelta);
      }
      if (force) _bump();
      return;
    }
    if (originDelta != Offset.zero) {
      tr.offset += originDelta;
      onWindowOriginShifted?.call(originDelta);
    }
    if (shouldClamp) {
      final vp = layoutViewport ?? expectedVp;
      tr.offset = WindowFit.clampOffsetForViewport(
        tr.offset,
        contentSize * tr.scale,
        vp,
        centerSmallImages: settings.centerSmallImages,
      );
      _rememberLock();
    }
    if (force) _bump();
  }

  void _scheduleWindowBounds(
    Rect target, {
    bool compensateZoomOrigin = false,
    bool stripOrigin = false,
    Offset? cursorSnapLocal,
    int? cursorSnapEpoch,
  }) {
    if (isStageMode) {
      _applyStageBounds(
        target,
        compensateZoomOrigin: compensateZoomOrigin,
        stripOrigin: stripOrigin,
        cursorSnapLocal: cursorSnapLocal,
        cursorSnapEpoch: cursorSnapEpoch,
      );
      return;
    }
    final prev = _windowBounds;
    if (_boundsNearEqual(prev, target)) {
      if (cursorSnapLocal != null &&
          cursorSnapEpoch != null &&
          _applyingWindowBounds) {
        _pendingCursorSnapLocal = cursorSnapLocal;
        _pendingCursorSnapBounds = target;
        _pendingCursorSnapEpoch = cursorSnapEpoch;
      }
      return;
    }
    if (!compensateZoomOrigin) {
      _zoomSessionEpoch++;
      _clearPendingOriginShift();
    }
    _windowBounds = target;
    _pendingWindowBounds = target;
    _pendingBoundsCompensateOrigin = compensateZoomOrigin;
    _pendingBoundsStripOrigin = stripOrigin;
    _pendingBoundsZoomEpoch = _zoomSessionEpoch;
    _pendingCursorSnapLocal = cursorSnapLocal;
    _pendingCursorSnapBounds = cursorSnapLocal != null ? target : null;
    _pendingCursorSnapEpoch = cursorSnapEpoch ?? 0;
    _programmaticResizeUntil = DateTime.now().add(
      const Duration(milliseconds: 450),
    );
    if (!_applyingWindowBounds) {
      unawaited(_drainWindowBoundsQueue());
    }
  }

  Future<void> _drainWindowBoundsQueue() async {
    if (_applyingWindowBounds) return;
    _applyingWindowBounds = true;
    try {
      while (_pendingWindowBounds != null && !closing) {
        final target = _pendingWindowBounds!;
        final compensate = _pendingBoundsCompensateOrigin;
        final stripOrigin = _pendingBoundsStripOrigin;
        final epoch = _pendingBoundsZoomEpoch;
        _pendingWindowBounds = null;
        _pendingBoundsCompensateOrigin = false;
        _pendingBoundsStripOrigin = false;
        final prevApplied = _appliedWindowBounds ?? _windowBounds;
        _programmaticResizeUntil = DateTime.now().add(
          const Duration(milliseconds: 450),
        );
        if (compensate &&
            epoch == _zoomSessionEpoch &&
            prevApplied != null &&
            image != null) {
          _pendingOriginFrom = prevApplied;
          _pendingOriginTo = target;
          _pendingOriginEpoch = epoch;
          _pendingOriginClamp = !_zoomSessionActive;
          _pendingOriginStrip = stripOrigin;
        } else {
          _clearPendingOriginShift();
        }
        try {
          await windowManager.setBounds(target);
        } catch (_) {
          _clearPendingOriginShift();
          _pendingCursorSnapLocal = null;
          _pendingCursorSnapBounds = null;
          _hostWindowBounds = target;
          if (!isStageMode) {
            _appliedWindowBounds = target;
          }
          if (compensate &&
              !stripOrigin &&
              epoch == _zoomSessionEpoch &&
              !_zoomSessionActive &&
              image != null) {
            final vp = Size(
              target.width,
              math.max(1.0, target.height - _chromeHeight),
            );
            tr.offset = WindowFit.clampOffsetForViewport(
              tr.offset,
              contentSize * tr.scale,
              vp,
              centerSmallImages: settings.centerSmallImages,
            );
            _rememberLock();
            _bump();
          }
          break;
        }
        // 若 LayoutBuilder 已在窗口新尺寸到达同帧消费过补偿，则此处自动幂等跳过。
        _hostWindowBounds = target;
        if (_pendingOriginTo != null) {
          _applyPendingOriginShift(force: true);
        } else if (!isStageMode) {
          _appliedWindowBounds = target;
        }
        if (_pendingWindowBounds == null && !closing) {
          final snapLocal = _pendingCursorSnapLocal;
          final snapBounds = _pendingCursorSnapBounds;
          final snapEpoch = _pendingCursorSnapEpoch;
          _pendingCursorSnapLocal = null;
          _pendingCursorSnapBounds = null;
          if (snapLocal != null &&
              snapBounds != null &&
              snapEpoch == _clickFlipEpoch &&
              !overlayModalOpen &&
              settings.clickPageAnchor == ClickPageAnchor.cursorFollowWindow) {
            final moved = await PlatformOps.moveCursorToWindowLocal(snapLocal);
            if (moved && snapEpoch == _clickFlipEpoch) {
              _lastClickFlipScreenPos = snapBounds.topLeft + snapLocal;
            }
          }
        }
      }
    } finally {
      _applyingWindowBounds = false;
      _programmaticResizeUntil = DateTime.now().add(
        const Duration(milliseconds: 250),
      );
    }
  }

  @visibleForTesting
  void setWindowMetricsForTest({
    Rect? workArea,
    Rect? windowBounds,
    Rect? hostWindowBounds,
  }) {
    _workArea = workArea;
    _windowBounds = windowBounds;
    _appliedWindowBounds = windowBounds;
    _hostWindowBounds =
        hostWindowBounds ??
        (PlatformOps.supportsNativeStageWindow ? workArea : windowBounds);
    _syncStageState();
  }

  // ---------------------------------------------------------------------------
  // 模式切换
  // ---------------------------------------------------------------------------
  Future<void> setMode(ViewMode m, {bool toast = true}) async {
    if (mode == m) return;
    _resetClickFlipSession();
    final wasDouble = mode == ViewMode.doublePage;
    // 锁定模式从当前画面开始锁定，而不是重新适配后才锁定。
    // 滚动模式里 tr.scale 没有意义，用 stripZoom 换算。
    if (m == ViewMode.focusLock || m == ViewMode.centerLock) {
      if (mode.isScrollMode) {
        tr.scale = fitScale(ViewMode.fitWidth) * stripZoom;
        _centerContent();
      }
      _captureLock();
    }
    mode = m;
    if (m.isScrollMode) stripTransform.reset();
    if (settings.rememberViewMode) {
      settingsService.update((s) => s.defaultViewMode = m, notify: false);
    }
    if (m == ViewMode.doublePage || wasDouble) {
      await reload();
    } else {
      applyFitForMode();
      if (m == ViewMode.originalSize) {
        unawaited(_maybeUpgradeQuality());
      }
    }
    if (m == ViewMode.comic) {
      comicJumpTick++;
    }
    if (toast) showToast(m.label);
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 动图
  // ---------------------------------------------------------------------------
  void _setupAnimation() {
    _animTimer?.cancel();
    _animTimer = null;
    frameIndex = 0;
    animPlaying = settings.animAutoPlay;
    if (image != null && image!.animated && animPlaying) _scheduleFrame();
  }

  void _scheduleFrame() {
    final img = image;
    if (img == null || !img.animated || !animPlaying) return;
    final d = img.frameAt(frameIndex).duration;
    final ms = math.max(10, (d.inMilliseconds / settings.animSpeed).round());
    late final Timer t;
    t = Timer(Duration(milliseconds: ms), () async {
      final next = (frameIndex + 1) % img.frameCount;
      // 流式动图：先把下一帧解出来再切换；全缓存的动图这里立即完成
      final second = secondImage;
      await Future.wait([
        img.ensureFrame(next),
        if (second != null && second.animated) second.ensureFrame(next),
      ]);
      if (_animTimer != t || closing || !animPlaying || image == null) return;
      frameIndex = next % image!.frameCount;
      frameTick.value++;
      _bump();
      _scheduleFrame();
    });
    _animTimer = t;
  }

  void toggleAnimPlay() {
    if (image == null || !image!.animated) return;
    animPlaying = !animPlaying;
    _animTimer?.cancel();
    if (animPlaying) _scheduleFrame();
    showToast(animPlaying ? lt("播放") : lt("暂停"));
    notifyListeners();
  }

  void stepFrame(int delta) {
    final img = image;
    if (img == null || !img.animated) return;
    animPlaying = false;
    _animTimer?.cancel();
    frameIndex = (frameIndex + delta) % img.frameCount;
    if (frameIndex < 0) frameIndex += img.frameCount;
    final target = frameIndex;
    if (img.streaming) {
      img.ensureFrame(target).then((_) {
        if (image == img && frameIndex == target) {
          frameTick.value++;
          _bump();
        }
      });
    }
    frameTick.value++;
    _bump();
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 导航
  // ---------------------------------------------------------------------------
  Future<void> navigate(int delta) => _navigate(delta);

  Future<void> _navigate(int delta, {_ClickFlipAnchor? anchor}) async {
    if (folder.isEmpty) return;
    if (anchor == null) _resetClickFlipSession();
    _navDirection = delta < 0 ? -1 : 1;
    final step = mode == ViewMode.doublePage ? delta * 2 : delta;
    if (!folder.step(step)) return;
    clearToast();
    // 锁定模式不是“原封不动”，而是重新应用锁定的缩放率 + 锚点，
    // 同分辨率结果完全一致，不同分辨率也不会飞到画面外。
    await _reload(clickFlipAnchor: anchor);
    if (mode == ViewMode.comic) _scrollToCurrentInComic();
    if (mode == ViewMode.longStrip) _resetStripScroll();
  }

  Future<void> navigateSingle(int delta) async {
    if (folder.isEmpty) return;
    _resetClickFlipSession();
    _navDirection = delta < 0 ? -1 : 1;
    if (!folder.step(delta)) return;
    clearToast();
    await reload();
    if (mode == ViewMode.comic) _scrollToCurrentInComic();
    if (mode == ViewMode.longStrip) _resetStripScroll();
  }

  Future<void> goToIndex(int i) async {
    final prev = folder.index;
    _resetClickFlipSession();
    if (!folder.goTo(i)) return;
    _navDirection = folder.index < prev ? -1 : 1;
    clearToast();
    await reload();
    if (mode == ViewMode.comic) _scrollToCurrentInComic();
    if (mode == ViewMode.longStrip) _resetStripScroll();
  }

  void _scrollToCurrentInComic() {
    comicJumpTick++;
    notifyListeners();
  }

  void _resetStripScroll() {
    stripTransform.offset = Offset.zero;
    stripWheelPan?.call(Offset.zero);
    _bump();
  }

  // ---------------------------------------------------------------------------
  // HUD / 提示
  // ---------------------------------------------------------------------------
  void showToast(String msg) {
    if (!settings.showHud) return;
    hudNotifier.value = msg;
    _hudTimer?.cancel();
    _hudTimer = Timer(Duration(milliseconds: settings.hudDurationMs), () {
      hudNotifier.value = null;
    });
  }

  void clearToast() {
    _hudTimer?.cancel();
    _hudTimer = null;
    if (hudNotifier.value != null) {
      hudNotifier.value = null;
    }
  }

  // ---------------------------------------------------------------------------
  // 幻灯片
  // ---------------------------------------------------------------------------
  void toggleSlideshow() {
    if (_slideshowTimer != null) {
      _slideshowTimer!.cancel();
      _slideshowTimer = null;
      showToast(lt("幻灯片已停止"));
    } else {
      _slideshowTimer = Timer.periodic(
        Duration(milliseconds: settings.slideshowIntervalMs),
        (_) {
          if (settings.slideshowRandom) {
            goToIndex(math.Random().nextInt(math.max(1, folder.count)));
          } else {
            if (!settings.slideshowLoop && folder.index >= folder.count - 1) {
              toggleSlideshow();
              return;
            }
            navigate(1);
          }
        },
      );
      showToast(lt("幻灯片放映中 {0}s", [settings.slideshowIntervalMs ~/ 1000]));
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // 文件操作
  // ---------------------------------------------------------------------------
  Future<void> deleteCurrent() async {
    final path = folder.currentPath;
    if (path == null) return;
    if (settings.confirmDelete) {
      final ok = await ui?.confirmDelete(p.basename(path)) ?? false;
      if (!ok) return;
    }
    images.evict(path);
    var done = false;
    if (settings.deleteToTrash) done = await PlatformOps.moveToTrash(path);
    if (!done) {
      try {
        await File(path).delete();
        done = true;
      } catch (e) {
        showToast(lt("删除失败: {0}", [e]));
        return;
      }
    }
    folder.removeCurrent();
    showToast(lt("已删除 {0}", [p.basename(path)]));
    await reload();
  }

  Future<void> renameCurrent() async {
    final path = folder.currentPath;
    if (path == null) return;
    final name = await ui?.promptRename(p.basename(path));
    if (name == null || name.isEmpty) return;
    final target = p.join(p.dirname(path), name);
    try {
      await File(path).rename(target);
      images.evict(path);
      folder.replaceCurrentPath(target);
      showToast(lt("已重命名"));
      await reload();
    } catch (e) {
      showToast(lt("重命名失败: {0}", [e]));
    }
  }

  Future<void> copyMarkedTo({required bool move}) async {
    if (marks.count == 0) {
      showToast(lt("没有标记的文件"));
      return;
    }
    final dir = await ui?.pickDirectory();
    if (dir == null) return;
    var n = 0;
    for (final path in marks.all.toList()) {
      try {
        final target = p.join(dir, p.basename(path));
        if (move) {
          await File(path).rename(target);
        } else {
          await File(path).copy(target);
        }
        n++;
      } catch (_) {}
    }
    showToast(lt("{0} {1} 个文件", [move ? lt('已移动') : lt('已复制'), n]));
    if (move) await folder.refresh();
  }

  // ---------------------------------------------------------------------------
  // 窗口
  // ---------------------------------------------------------------------------
  bool _maximizedBeforeFullscreen = false;

  /// 进入/退出全屏。
  ///
  /// Windows 上 window_manager 直接对「已最大化」的窗口设全屏是无效的
  /// （窗口仍处于 SW_MAXIMIZE，SetWindowPos 的尺寸会被忽略，任务栏还盖在上面，
  /// 同时 WS_MAXIMIZEBOX 被摘掉导致之后最大化/最小化失灵），
  /// 所以这里先取消最大化再进全屏，退出时再还原。
  Future<void> setFullscreen(bool on) async {
    if (on) {
      _maximizedBeforeFullscreen = await windowManager.isMaximized();
      if (_maximizedBeforeFullscreen) {
        await windowManager.unmaximize();
        // 等一下让 Windows 真正退出 zoomed 状态，否则全屏尺寸不生效
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      await windowManager.setFullScreen(true);
    } else {
      await windowManager.setFullScreen(false);
      await _ensureWindowControlsEnabled();
      await PlatformOps.applyTransparentViewerStyle();
      if (_maximizedBeforeFullscreen) {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        await windowManager.maximize();
      }
      _maximizedBeforeFullscreen = false;
    }
    isFullscreen = on;
    _syncStageState();
    if (!on) {
      unawaited(refreshWindowMetrics(fitIfReady: true));
    }
    notifyListeners();
  }

  Future<void> toggleFullscreen() async =>
      setFullscreen(!(await windowManager.isFullScreen()));

  /// 系统侧全屏状态发生变化（窗口事件）时同步
  void syncFullscreen(bool on) {
    if (isFullscreen == on) return;
    _resetClickFlipSession();
    isFullscreen = on;
    _syncStageState();
    if (!on) {
      unawaited(PlatformOps.applyTransparentViewerStyle());
      unawaited(refreshWindowMetrics(fitIfReady: true));
    }
    notifyListeners();
  }

  Future<void> _ensureWindowControlsEnabled() async {
    if (!Platform.isWindows && !Platform.isMacOS) return;
    try {
      await windowManager.setResizable(true);
      await windowManager.setMinimizable(true);
      await windowManager.setMaximizable(true);
    } catch (_) {
      // 某些平台/窗口管理器不支持这些 flag，忽略即可。
    }
  }

  /// 全屏时系统不允许最小化（window_manager 会直接忽略），先退出全屏
  Future<void> minimizeWindow() async {
    if (isFullscreen || await windowManager.isFullScreen()) {
      await setFullscreen(false);
    }
    await _ensureWindowControlsEnabled();
    await windowManager.minimize();
  }

  Future<void> toggleMaximize() async {
    // 全屏状态下最大化按钮的语义 = 退出全屏
    if (isFullscreen || await windowManager.isFullScreen()) {
      await setFullscreen(false);
      return;
    }
    await _ensureWindowControlsEnabled();
    if (await windowManager.isMaximized()) {
      await windowManager.unmaximize();
    } else {
      await windowManager.maximize();
    }
  }

  Future<void> toggleAlwaysOnTop() async {
    alwaysOnTop = !alwaysOnTop;
    await windowManager.setAlwaysOnTop(alwaysOnTop);
    settingsService.update((s) => s.alwaysOnTop = alwaysOnTop);
    showToast(alwaysOnTop ? lt("窗口置顶") : lt("取消置顶"));
  }

  Future<void> fitWindowToImage() async {
    if (image == null) return;
    _resetClickFlipSession();
    await refreshWindowMetrics();
    if (!isFullscreen && !isMaximized) {
      applyFitForMode(allowWindowResize: true);
    }
    showToast(lt("窗口适应图片"));
  }

  /// 保存窗口位置尺寸
  Future<void> persistBounds() async {
    if (settings.startupPlacement != StartupPlacement.remember) return;
    try {
      if (isStageMode && _windowBounds != null && !_windowBounds!.isEmpty) {
        final b = _windowBounds!;
        settingsService.update((c) {
          c.savedX = b.left;
          c.savedY = b.top;
          c.savedWidth = b.width;
          c.savedHeight = b.height;
        }, notify: false);
        return;
      }
      if (await windowManager.isMaximized() ||
          await windowManager.isFullScreen()) {
        return;
      }
      final b = await windowManager.getBounds();
      settingsService.update((c) {
        c.savedX = b.left;
        c.savedY = b.top;
        c.savedWidth = b.width;
        c.savedHeight = b.height;
      }, notify: false);
    } catch (_) {}
  }

  /// 安全关窗：先把窗口藏起来（观感上立刻关闭），再存配置、销毁
  Future<void> requestClose() async {
    if (closing) return;
    closing = true;
    unawaited(PlatformOps.setStageInputRegion(enabled: false));
    _animTimer?.cancel();
    _slideshowTimer?.cancel();
    _hudTimer?.cancel();
    _qualityTimer?.cancel();
    _interactTimer?.cancel();
    _zoomSettleTimer?.cancel();

    // 保险：无论下面哪一步卡住，最多 1.2s 后强制退出
    Timer(const Duration(milliseconds: 1200), () => exit(0));

    // 先采集窗口位置（藏起来之后就拿不到了），再立即隐藏
    try {
      await persistBounds();
    } catch (_) {}
    try {
      await windowManager.hide();
    } catch (_) {}
    try {
      await settingsService.saveNow();
    } catch (_) {}
    try {
      await SingleInstance.release();
    } catch (_) {}
    try {
      await windowManager.destroy();
    } catch (_) {}
    exit(0);
  }

  // ---------------------------------------------------------------------------
  // 动作分发
  // ---------------------------------------------------------------------------
  Future<void> invoke(AppAction action) async {
    switch (action) {
      case AppAction.nextImage:
        await navigate(1);
      case AppAction.prevImage:
        await navigate(-1);
      case AppAction.nextSingle:
        await navigateSingle(1);
      case AppAction.prevSingle:
        await navigateSingle(-1);
      case AppAction.firstImage:
        await goToIndex(0);
      case AppAction.lastImage:
        await goToIndex(folder.count - 1);
      case AppAction.jumpForward:
        await goToIndex(folder.index + 10);
      case AppAction.jumpBackward:
        await goToIndex(folder.index - 10);
      case AppAction.reload:
        final path = folder.currentPath;
        if (path != null) images.evict(path);
        await folder.refresh();
        await reload();

      case AppAction.zoomIn:
        if (mode.isScrollMode) {
          if (settings.smoothZoom &&
              settings.zoomAnimMs > 0 &&
              onStripSmoothZoom != null) {
            onStripSmoothZoom!(settings.zoomStep, viewport.center(Offset.zero));
          } else {
            setStripZoom(stripZoom * settings.zoomStep);
          }
        } else if (settings.smoothZoom &&
            settings.zoomAnimMs > 0 &&
            onSmoothZoom != null) {
          onSmoothZoom!(settings.zoomStep, viewport.center(Offset.zero));
        } else {
          zoomBy(settings.zoomStep);
          showToast('$displayZoomPercent%');
        }
      case AppAction.zoomOut:
        if (mode.isScrollMode) {
          if (settings.smoothZoom &&
              settings.zoomAnimMs > 0 &&
              onStripSmoothZoom != null) {
            onStripSmoothZoom!(
              1 / settings.zoomStep,
              viewport.center(Offset.zero),
            );
          } else {
            setStripZoom(stripZoom / settings.zoomStep);
          }
        } else if (settings.smoothZoom &&
            settings.zoomAnimMs > 0 &&
            onSmoothZoom != null) {
          onSmoothZoom!(1 / settings.zoomStep, viewport.center(Offset.zero));
        } else {
          zoomBy(1 / settings.zoomStep);
          showToast('$displayZoomPercent%');
        }
      case AppAction.zoomOriginal:
        if (mode.isScrollMode) {
          resetStripView();
        } else {
          setZoom(originalPixelScale);
          showToast('$displayZoomPercent%');
        }
      case AppAction.zoomFit:
        if (mode.isScrollMode) {
          resetStripView();
        } else {
          applyFitForMode();
        }
        showToast(lt("适应窗口"));
      case AppAction.scrollUp:
        _scrollOrPan(Offset(0, settings.keyPanStep));
      case AppAction.scrollDown:
        _scrollOrPan(Offset(0, -settings.keyPanStep));
      case AppAction.scrollLeft:
        _scrollOrPan(Offset(settings.keyPanStep, 0));
      case AppAction.scrollRight:
        _scrollOrPan(Offset(-settings.keyPanStep, 0));
      case AppAction.pageUp:
        _scrollOrPan(Offset(0, viewport.height * 0.9));
      case AppAction.pageDown:
        _scrollOrPan(Offset(0, -viewport.height * 0.9));

      case AppAction.mode1:
        await setMode(ViewMode.autoFit);
      case AppAction.mode2:
        await setMode(ViewMode.focusLock);
      case AppAction.mode3:
        await setMode(ViewMode.fitWidth);
      case AppAction.mode4:
        await setMode(ViewMode.fitHeight);
      case AppAction.mode5:
        await setMode(ViewMode.centerLock);
      case AppAction.mode6:
        await setMode(ViewMode.doublePage);
      case AppAction.mode7:
        await setMode(ViewMode.comic);
      case AppAction.mode8:
        await setMode(ViewMode.longStrip);
      case AppAction.mode9:
        await setMode(ViewMode.originalSize);

      case AppAction.sortNameAsc:
        _sort(SortField.name, true);
      case AppAction.sortNameDesc:
        _sort(SortField.name, false);
      case AppAction.sortTimeAsc:
        _sort(SortField.time, true);
      case AppAction.sortTimeDesc:
        _sort(SortField.time, false);
      case AppAction.sortSizeAsc:
        _sort(SortField.size, true);
      case AppAction.sortSizeDesc:
        _sort(SortField.size, false);
      case AppAction.sortRandom:
        _sort(SortField.random, true);

      case AppAction.openFile:
        final path = await ui?.pickImageFile();
        if (path != null) await open(path);
      case AppAction.openFolder:
        final dir = await ui?.pickDirectory();
        if (dir != null) await open(dir);
      case AppAction.revealInFolder:
        final path = folder.currentPath;
        if (path != null) await PlatformOps.revealInFileManager(path);
      case AppAction.toggleMark:
        final path = folder.currentPath;
        if (path != null) {
          marks.toggle(path);
          showToast(marks.isMarked(path) ? lt("已标记") : lt("取消标记"));
          notifyListeners();
        }
      case AppAction.showMarked:
        if (folder.markedOnly) {
          folder.clearMarkFilter();
          showToast(lt("显示全部"));
        } else if (marks.count == 0) {
          showToast(lt("还没有标记任何文件"));
        } else {
          folder.applyMarkFilter(marks.all);
          showToast(lt("只看标记项（{0}）", [folder.count]));
          await reload();
        }
        notifyListeners();
      case AppAction.toggleFlatten:
        await toggleFlatten();
      case AppAction.copyMarked:
        await copyMarkedTo(move: false);
      case AppAction.moveMarked:
        await copyMarkedTo(move: true);
      case AppAction.deleteFile:
        await deleteCurrent();
      case AppAction.renameFile:
        await renameCurrent();
      case AppAction.copyImage:
        final path = folder.currentPath;
        if (path != null) {
          final current = image;
          final frame = current != null && !current.disposed
              ? current.frameAt(frameIndex).image
              : null;
          final ok = await PlatformOps.copyImageToClipboard(
            path,
            decoded: frame,
            animated: current != null && !current.disposed && current.animated,
          );
          showToast(ok ? lt("已复制图片") : lt("复制失败（缺少系统工具？）"));
        }
      case AppAction.copyPath:
        final path = folder.currentPath;
        if (path != null) {
          await PlatformOps.copyText(path);
          showToast(lt("已复制路径"));
        }
      case AppAction.pasteOpen:
        final path = await PlatformOps.clipboardImagePath();
        if (path != null) {
          await open(path);
        } else {
          showToast(lt("剪贴板里没有可打开的文件"));
        }
      case AppAction.openWithSystem:
        final path = folder.currentPath;
        if (path != null) await PlatformOps.openWithSystem(path);
      case AppAction.batchConvert:
        // 有标记项就转换全部标记项，否则只转换当前图片
        final paths = marks.count > 0
            ? marks.all.toList()
            : [if (folder.currentPath != null) folder.currentPath!];
        if (paths.isEmpty) {
          showToast(lt("没有可转换的图片"));
        } else if (!await PlatformOps.launchBatch(paths)) {
          showToast(lt("启动批量转换失败"));
        }

      case AppAction.rotateCW:
        tr.quarter = (tr.quarter + 1) % 4;
        applyFitForMode();
        showToast(lt("旋转 {0}°", [tr.quarter * 90]));
      case AppAction.rotateCCW:
        tr.quarter = (tr.quarter + 3) % 4;
        applyFitForMode();
        showToast(lt("旋转 {0}°", [tr.quarter * 90]));
      case AppAction.flipHorizontal:
        tr.flipH = !tr.flipH;
        showToast(lt("水平翻转"));
        notifyListeners();
      case AppAction.flipVertical:
        tr.flipV = !tr.flipV;
        showToast(lt("垂直翻转"));
        notifyListeners();
      case AppAction.resetTransform:
        tr.reset();
        _lockedScale = null;
        _lockedAnchor = null;
        if (mode.isScrollMode) resetStripView();
        applyFitForMode();
        showToast(lt("已重置"));

      case AppAction.animTogglePlay:
        toggleAnimPlay();
      case AppAction.animNextFrame:
        stepFrame(1);
      case AppAction.animPrevFrame:
        stepFrame(-1);
      case AppAction.animSlower:
        settingsService.update(
          (s) => s.animSpeed = math.max(0.1, s.animSpeed - 0.25),
        );
        showToast(lt("速度 {0}x", [settings.animSpeed.toStringAsFixed(2)]));
      case AppAction.animFaster:
        settingsService.update(
          (s) => s.animSpeed = math.min(8, s.animSpeed + 0.25),
        );
        showToast(lt("速度 {0}x", [settings.animSpeed.toStringAsFixed(2)]));

      case AppAction.toggleFullscreen:
        await toggleFullscreen();
      case AppAction.closeWindow:
        if (showGrid) {
          showGrid = false;
          _syncOverlayWindowSize();
          notifyListeners();
        } else if (isFullscreen) {
          await setFullscreen(false);
        } else {
          await requestClose();
        }
      case AppAction.minimizeWindow:
        await minimizeWindow();
      case AppAction.toggleMaximize:
        await toggleMaximize();
      case AppAction.toggleAlwaysOnTop:
        await toggleAlwaysOnTop();
      case AppAction.fitWindowToImage:
        await fitWindowToImage();

      case AppAction.toggleFilmstrip:
        showFilmstrip = !showFilmstrip;
        settingsService.update((s) => s.showFilmstrip = showFilmstrip);
        if (image != null) applyFitForMode();
      case AppAction.toggleStatusPanel:
        showStatusPanel = !showStatusPanel;
        _loadExif();
        settingsService.update((s) => s.showStatusPanel = showStatusPanel);
      case AppAction.toggleGrid:
        showGrid = !showGrid;
        _syncOverlayWindowSize();
        notifyListeners();
      case AppAction.toggleSlideshow:
        toggleSlideshow();
      case AppAction.toggleTheme:
        final next = switch (settings.theme) {
          ThemePref.system => ThemePref.light,
          ThemePref.light => ThemePref.dark,
          ThemePref.dark => ThemePref.system,
        };
        settingsService.update((s) => s.theme = next);
        showToast(next.label);
      case AppAction.openSettings:
        ui?.openSettings();
      case AppAction.showHelp:
        ui?.showHelp();
    }
  }

  /// 文件夹平铺开关。列表变了之后，网格 / 缩略图栏 / 漫画模式都直接用新列表，
  /// 这里只负责：当前图变了就重载、双页重算第二页、漫画模式滚回当前页。
  Future<void> toggleFlatten() async {
    if (folder.archivePath != null) {
      showToast(lt("压缩包已包含所有子文件夹的图片"));
      return;
    }
    if (folder.directory == null) return;
    final on = !folder.flat;
    final before = folder.currentPath;
    if (on) showToast(lt("正在扫描子文件夹…"));
    if (!await folder.setFlat(on)) return;
    if (folder.flat != on) return; // 扫描期间又切回去了
    showToast(on ? lt("文件夹平铺（{0} 张）", [folder.count]) : lt("退出文件夹平铺"));
    if (folder.currentPath != before || mode == ViewMode.doublePage) {
      await reload();
    }
    if (mode == ViewMode.comic) comicJumpTick++;
    _prefetchNeighbors();
    notifyListeners();
  }

  void _sort(SortField f, bool asc) {
    folder.sortBy(f, asc);
    settingsService.update((s) {
      s.sortField = f;
      s.sortAscending = asc;
    });
    showToast('${f.label}${asc ? ' ↑' : ' ↓'}');
  }

  void _scrollOrPan(Offset delta) {
    if (!mode.isScrollMode) {
      panBy(delta);
      return;
    }
    stripWheelPan?.call(Offset.zero);
    panStripBy(delta);
  }

  Offset? _canvasLocalToScreen(Offset localPos) {
    final bounds = _appliedWindowBounds ?? _windowBounds;
    if (bounds == null) return null;
    return bounds.topLeft + Offset(localPos.dx, localPos.dy + _topChromeHeight);
  }

  void _resetClickFlipSession({bool keepHomeCenter = false}) {
    _clickFlipEpoch++;
    if (!keepHomeCenter) _clickFlipHomeCenter = null;
    _lastClickFlipScreenPos = null;
    _lastClickFlipGoPrev = null;
    _pendingCursorSnapLocal = null;
    _pendingCursorSnapBounds = null;
  }

  _ClickFlipAnchor? _beginClickFlip({
    required Offset? screenPos,
    required ClickPageSide side,
    required bool? goPrev,
  }) {
    if (settings.clickPageAnchor == ClickPageAnchor.none ||
        screenPos == null ||
        !_canAutoFitWindow ||
        mode.isScrollMode) {
      _resetClickFlipSession();
      return null;
    }
    _clickFlipHomeCenter ??= (_appliedWindowBounds ?? _windowBounds)?.center;
    _lastClickFlipScreenPos = screenPos;
    _lastClickFlipGoPrev = goPrev;
    _pendingCursorSnapLocal = null;
    _pendingCursorSnapBounds = null;
    return _ClickFlipAnchor(
      screenPos: screenPos,
      side: side,
      epoch: _clickFlipEpoch,
    );
  }

  /// 画布悬停回调：用户主动明显移动鼠标时解除原地连点方向锁并取消待执行光标吸附。
  void notePointerHover(Offset localPos) {
    if (_lastClickFlipScreenPos == null && _pendingCursorSnapLocal == null) {
      return;
    }
    if (_applyingWindowBounds || _pendingWindowBounds != null) return;
    final screenPos = _canvasLocalToScreen(localPos);
    if (screenPos == null) return;
    final ref = _lastClickFlipScreenPos;
    if (ref != null && (screenPos - ref).distance > 12.0) {
      _resetClickFlipSession(keepHomeCenter: true);
    }
  }

  /// 执行当前查看方式配置的鼠标左键单击动作（覆盖全部 9 种查看方式）。
  void handleLeftClick(Offset localPos, Size canvasSize) {
    final action = settings.mouseFor(mode).leftClick;
    switch (action) {
      case ClickAction.none:
        return;
      case ClickAction.leftRightPage:
        final width = canvasSize.width > 0 ? canvasSize.width : viewport.width;
        final screenPos = _canvasLocalToScreen(localPos);
        final anchorMode = settings.clickPageAnchor;
        var goPrev = width > 0 && localPos.dx < width / 2;
        if (anchorMode != ClickPageAnchor.none &&
            screenPos != null &&
            _lastClickFlipScreenPos != null &&
            _lastClickFlipGoPrev != null &&
            (screenPos - _lastClickFlipScreenPos!).distance < 8.0) {
          goPrev = _lastClickFlipGoPrev!;
        }
        final anchor = _beginClickFlip(
          screenPos: screenPos,
          side: goPrev ? ClickPageSide.left : ClickPageSide.right,
          goPrev: goPrev,
        );
        unawaited(_navigate(goPrev ? -1 : 1, anchor: anchor));
      case ClickAction.nextImage:
        final anchor = _beginClickFlip(
          screenPos: _canvasLocalToScreen(localPos),
          side: ClickPageSide.any,
          goPrev: null,
        );
        unawaited(_navigate(1, anchor: anchor));
      case ClickAction.prevImage:
        final anchor = _beginClickFlip(
          screenPos: _canvasLocalToScreen(localPos),
          side: ClickPageSide.any,
          goPrev: null,
        );
        unawaited(_navigate(-1, anchor: anchor));
      case ClickAction.toggleZoom:
        _resetClickFlipSession();
        cancelSmoothZoom();
        if (mode.isScrollMode) {
          if ((stripZoom - 1.0).abs() < 0.01) {
            setStripZoom(2.0, focal: localPos);
          } else {
            resetStripView();
          }
        } else if (mode == ViewMode.originalSize) {
          final fit = fitScale(ViewMode.autoFit);
          if ((tr.scale - originalPixelScale).abs() < 0.01) {
            setZoom(fit, focal: localPos);
          } else {
            applyFitForMode();
          }
        } else {
          final fit = fitScale(mode);
          if ((tr.scale - fit).abs() < 0.01) {
            setZoom(originalPixelScale, focal: localPos);
          } else {
            applyFitForMode();
          }
        }
      case ClickAction.toggleFullscreen:
        _resetClickFlipSession();
        unawaited(toggleFullscreen());
      case ClickAction.maximize:
        _resetClickFlipSession();
        unawaited(toggleMaximize());
      case ClickAction.togglePlay:
        toggleAnimPlay();
      case ClickAction.closeWindow:
        _resetClickFlipSession();
        unawaited(requestClose());
    }
  }

  // ---------------------------------------------------------------------------
  // 滚动模式（漫画 / 长图）的滚轮
  // ---------------------------------------------------------------------------

  /// 漫画 / 长图模式的滚轮分派：走各模式自己的鼠标绑定，
  /// 平移交给虚拟画布，不再受 ScrollPosition 边界限制。
  void handleStripWheel(PointerScrollEvent e, {Offset? focal}) {
    final b = settings.mouseFor(mode);
    final keys = HardwareKeyboard.instance;
    var action = b.wheel;
    if (keys.isControlPressed) {
      action = b.ctrlWheel;
    } else if (keys.isShiftPressed) {
      action = b.shiftWheel;
    } else if (keys.isAltPressed) {
      action = b.altWheel;
    }
    var d = e.scrollDelta.dy;
    if (d == 0) d = e.scrollDelta.dx;
    if (b.invertWheel) d = -d;
    if (d == 0) return;
    switch (action) {
      case WheelAction.none:
        return;
      case WheelAction.switchImage:
        navigate(d > 0 ? 1 : -1);
      case WheelAction.switchSingle:
        navigateSingle(d > 0 ? 1 : -1);
      case WheelAction.zoom:
        final factor = wheelZoomFactor(d, 1.08);
        if (factor == 1.0) return;
        if (settings.smoothZoom &&
            settings.zoomAnimMs > 0 &&
            onStripSmoothZoom != null) {
          onStripSmoothZoom!(factor, focal ?? viewport.center(Offset.zero));
        } else {
          setStripZoom(stripZoom * factor, focal: focal);
        }
      case WheelAction.scrollVertical:
        wheelScroll(d.sign * settings.scrollStep, horizontal: false);
      case WheelAction.scrollHorizontal:
        wheelScroll(d.sign * settings.scrollStep, horizontal: true);
    }
  }

  void wheelScroll(double delta, {required bool horizontal}) {
    final movement = horizontal ? Offset(-delta, 0) : Offset(0, -delta);
    if (stripWheelPan != null) {
      stripWheelPan!(movement);
    } else {
      panStripBy(movement);
    }
  }

  // ---------------------------------------------------------------------------
  @override
  void dispose() {
    _metadataDisposed = true;
    metadata.cancel();
    folder.removeListener(_onFolderChanged);
    _animTimer?.cancel();
    _hudTimer?.cancel();
    _slideshowTimer?.cancel();
    _interactTimer?.cancel();
    _qualityTimer?.cancel();
    _exifDebounce?.cancel();
    _zoomSettleTimer?.cancel();
    transformTick.dispose();
    hudNotifier.dispose();
    frameTick.dispose();
    stageRectNotifier.dispose();
    super.dispose();
  }
}

/// 让子树拿到 ViewerState
class ViewerScope extends InheritedNotifier<ViewerState> {
  const ViewerScope({
    super.key,
    required ViewerState state,
    required super.child,
  }) : super(notifier: state);

  static ViewerState of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<ViewerScope>();
    assert(scope != null, lt("ViewerScope 未找到"));
    return scope!.notifier!;
  }

  static ViewerState read(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<ViewerScope>();
    return scope!.notifier!;
  }
}
