import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/theme/spyce_colors.dart';

/// Opens a full-screen interactive image cropper with draggable 4 edges,
/// 4 corners, drag-to-move crop frame, aspect ratio presets, and 90° rotate.
/// Returns the cropped temporary [File], or `null` if the user cancels.
Future<File?> showImageCropper(
  BuildContext context, {
  required File imageFile,
  String title = 'Crop photo',
  String confirmLabel = 'Done',
  double? initialAspectRatio,
}) {
  return Navigator.of(context, rootNavigator: true).push<File?>(
    MaterialPageRoute<File?>(
      fullscreenDialog: true,
      builder: (_) => ImageCropPage(
        imageFile: imageFile,
        title: title,
        confirmLabel: confirmLabel,
        initialAspectRatio: initialAspectRatio,
      ),
    ),
  );
}

class _AspectPreset {
  const _AspectPreset(this.label, this.ratio);
  final String label;

  /// Null means freeform (all 4 edges and 4 corners move freely).
  final double? ratio;
}

enum _DragHandle {
  none,
  move,
  topLeft,
  topRight,
  bottomLeft,
  bottomRight,
  top,
  bottom,
  left,
  right,
}

class ImageCropPage extends StatefulWidget {
  const ImageCropPage({
    super.key,
    required this.imageFile,
    this.title = 'Crop photo',
    this.confirmLabel = 'Done',
    this.initialAspectRatio,
  });

  final File imageFile;
  final String title;
  final String confirmLabel;

  /// Null starts in Free mode so all 4 edges move freely right away.
  final double? initialAspectRatio;

  @override
  State<ImageCropPage> createState() => _ImageCropPageState();
}

class _ImageCropPageState extends State<ImageCropPage> {
  static const _presets = <_AspectPreset>[
    _AspectPreset('Free', null),
    _AspectPreset('4:5', 4 / 5),
    _AspectPreset('3:4', 3 / 4),
    _AspectPreset('1:1', 1.0),
  ];

  static const double _minCropSide = 64.0;

  ui.Image? _image;
  String? _loadError;
  bool _saving = false;

  late double? _selectedRatio;
  int _quarterTurns = 0;

  Size _viewportSize = Size.zero;
  Rect _imageRect = Rect.zero;
  Rect _cropRect = Rect.zero;
  bool _initializedLayout = false;

  _DragHandle _activeHandle = _DragHandle.none;
  Offset _dragStartPoint = Offset.zero;
  Rect _dragStartCrop = Rect.zero;

  @override
  void initState() {
    super.initState();
    _selectedRatio = widget.initialAspectRatio;
    _decodeImage();
  }

  Future<void> _decodeImage() async {
    try {
      final bytes = await widget.imageFile.readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      setState(() {
        _image = frame.image;
        _initializedLayout = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadError = 'Could not load image for cropping.');
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Size _rotatedImageSize(ui.Image img) {
    final w = img.width.toDouble();
    final h = img.height.toDouble();
    return _quarterTurns.isOdd ? Size(h, w) : Size(w, h);
  }

  Rect _computeImageRect(Size viewport, ui.Image img) {
    const pad = 22.0;
    final availW = math.max(1.0, viewport.width - pad * 2);
    final availH = math.max(1.0, viewport.height - pad * 2);
    final imgSize = _rotatedImageSize(img);
    final ratio = imgSize.width / math.max(1.0, imgSize.height);

    double w = availW;
    double h = w / ratio;
    if (h > availH) {
      h = availH;
      w = h * ratio;
    }
    return Rect.fromLTWH(
      (viewport.width - w) / 2,
      (viewport.height - h) / 2,
      w,
      h,
    );
  }

  Rect _defaultCropFor(Rect imageRect, double? ratio) {
    if (ratio == null || ratio <= 0) {
      return imageRect;
    }
    double w = imageRect.width;
    double h = w / ratio;
    if (h > imageRect.height) {
      h = imageRect.height;
      w = h * ratio;
    }
    return Rect.fromCenter(center: imageRect.center, width: w, height: h);
  }

  void _initLayout(Size viewport) {
    final img = _image;
    if (img == null || viewport.isEmpty) return;
    _viewportSize = viewport;
    _imageRect = _computeImageRect(viewport, img);
    _cropRect = _defaultCropFor(_imageRect, _selectedRatio);
    _initializedLayout = true;
  }

  void _selectRatio(double? ratio) {
    setState(() {
      _selectedRatio = ratio;
      if (_image != null && !_imageRect.isEmpty) {
        _cropRect = _defaultCropFor(_imageRect, ratio);
      }
    });
  }

  void _rotate90() {
    final img = _image;
    if (img == null || _viewportSize.isEmpty) return;
    setState(() {
      _quarterTurns = (_quarterTurns + 1) % 4;
      _imageRect = _computeImageRect(_viewportSize, img);
      _cropRect = _defaultCropFor(_imageRect, _selectedRatio);
    });
  }

  _DragHandle _hitTestHandle(Offset p, Rect r) {
    const cornerHit = 30.0;
    const edgeHit = 24.0;

    // 1) Corners take priority over edges
    if ((p - r.topLeft).distance <= cornerHit) return _DragHandle.topLeft;
    if ((p - r.topRight).distance <= cornerHit) return _DragHandle.topRight;
    if ((p - r.bottomLeft).distance <= cornerHit) return _DragHandle.bottomLeft;
    if ((p - r.bottomRight).distance <= cornerHit) {
      return _DragHandle.bottomRight;
    }

    // 2) All 4 edges
    final withinX = p.dx >= r.left - edgeHit && p.dx <= r.right + edgeHit;
    final withinY = p.dy >= r.top - edgeHit && p.dy <= r.bottom + edgeHit;
    if (withinX && (p.dy - r.top).abs() <= edgeHit) return _DragHandle.top;
    if (withinX && (p.dy - r.bottom).abs() <= edgeHit) {
      return _DragHandle.bottom;
    }
    if (withinY && (p.dx - r.left).abs() <= edgeHit) return _DragHandle.left;
    if (withinY && (p.dx - r.right).abs() <= edgeHit) return _DragHandle.right;

    // 3) Inside crop box → move whole box
    if (r.contains(p)) return _DragHandle.move;
    return _DragHandle.none;
  }

  void _onPanStart(DragStartDetails details) {
    if (_cropRect.isEmpty) return;
    _activeHandle = _hitTestHandle(details.localPosition, _cropRect);
    _dragStartPoint = details.localPosition;
    _dragStartCrop = _cropRect;
  }

  void _onPanUpdate(DragUpdateDetails details) {
    if (_activeHandle == _DragHandle.none || _imageRect.isEmpty) return;
    final delta = details.localPosition - _dragStartPoint;
    final bounds = _imageRect;
    final start = _dragStartCrop;
    final minW = math.min(_minCropSide, bounds.width);
    final minH = math.min(_minCropSide, bounds.height);

    if (_activeHandle == _DragHandle.move) {
      final dx = delta.dx.clamp(
        bounds.left - start.left,
        bounds.right - start.right,
      );
      final dy = delta.dy.clamp(
        bounds.top - start.top,
        bounds.bottom - start.bottom,
      );
      setState(() => _cropRect = start.shift(Offset(dx, dy)));
      return;
    }

    final ratio = _selectedRatio;
    if (ratio == null) {
      // Freeform: all 4 edges & 4 corners move independently inside bounds.
      var left = start.left;
      var top = start.top;
      var right = start.right;
      var bottom = start.bottom;

      switch (_activeHandle) {
        case _DragHandle.left:
          left = (start.left + delta.dx).clamp(bounds.left, right - minW);
        case _DragHandle.right:
          right = (start.right + delta.dx).clamp(left + minW, bounds.right);
        case _DragHandle.top:
          top = (start.top + delta.dy).clamp(bounds.top, bottom - minH);
        case _DragHandle.bottom:
          bottom = (start.bottom + delta.dy).clamp(top + minH, bounds.bottom);
        case _DragHandle.topLeft:
          left = (start.left + delta.dx).clamp(bounds.left, right - minW);
          top = (start.top + delta.dy).clamp(bounds.top, bottom - minH);
        case _DragHandle.topRight:
          right = (start.right + delta.dx).clamp(left + minW, bounds.right);
          top = (start.top + delta.dy).clamp(bounds.top, bottom - minH);
        case _DragHandle.bottomLeft:
          left = (start.left + delta.dx).clamp(bounds.left, right - minW);
          bottom = (start.bottom + delta.dy).clamp(top + minH, bounds.bottom);
        case _DragHandle.bottomRight:
          right = (start.right + delta.dx).clamp(left + minW, bounds.right);
          bottom = (start.bottom + delta.dy).clamp(top + minH, bounds.bottom);
        case _DragHandle.none:
        case _DragHandle.move:
          break;
      }
      setState(() => _cropRect = Rect.fromLTRB(left, top, right, bottom));
      return;
    }

    // Locked aspect ratio: both corners AND edges resize smoothly preserving ratio.
    final next = _resizeWithAspectRatio(
      handle: _activeHandle,
      start: start,
      delta: delta,
      bounds: bounds,
      ratio: ratio,
    );
    setState(() => _cropRect = next);
  }

  Rect _resizeWithAspectRatio({
    required _DragHandle handle,
    required Rect start,
    required Offset delta,
    required Rect bounds,
    required double ratio,
  }) {
    final minW = math.min(_minCropSide, bounds.width);
    final minH = math.min(_minCropSide, bounds.height);
    final minEffW = math.max(minW, minH * ratio);

    double fitWidth(double desiredW, double maxW, double maxH) {
      final capW = math.min(maxW, maxH * ratio);
      if (capW <= minEffW) return capW;
      return desiredW.clamp(minEffW, capW);
    }

    switch (handle) {
      case _DragHandle.topLeft:
        final anchor = start.bottomRight;
        final desiredW = math.max(
          anchor.dx - (start.left + delta.dx),
          (anchor.dy - (start.top + delta.dy)) * ratio,
        );
        final w = fitWidth(
          desiredW,
          anchor.dx - bounds.left,
          anchor.dy - bounds.top,
        );
        final h = w / ratio;
        return Rect.fromLTRB(anchor.dx - w, anchor.dy - h, anchor.dx, anchor.dy);

      case _DragHandle.topRight:
        final anchor = start.bottomLeft;
        final desiredW = math.max(
          (start.right + delta.dx) - anchor.dx,
          (anchor.dy - (start.top + delta.dy)) * ratio,
        );
        final w = fitWidth(
          desiredW,
          bounds.right - anchor.dx,
          anchor.dy - bounds.top,
        );
        final h = w / ratio;
        return Rect.fromLTRB(anchor.dx, anchor.dy - h, anchor.dx + w, anchor.dy);

      case _DragHandle.bottomLeft:
        final anchor = start.topRight;
        final desiredW = math.max(
          anchor.dx - (start.left + delta.dx),
          ((start.bottom + delta.dy) - anchor.dy) * ratio,
        );
        final w = fitWidth(
          desiredW,
          anchor.dx - bounds.left,
          bounds.bottom - anchor.dy,
        );
        final h = w / ratio;
        return Rect.fromLTRB(anchor.dx - w, anchor.dy, anchor.dx, anchor.dy + h);

      case _DragHandle.bottomRight:
        final anchor = start.topLeft;
        final desiredW = math.max(
          (start.right + delta.dx) - anchor.dx,
          ((start.bottom + delta.dy) - anchor.dy) * ratio,
        );
        final w = fitWidth(
          desiredW,
          bounds.right - anchor.dx,
          bounds.bottom - anchor.dy,
        );
        final h = w / ratio;
        return Rect.fromLTRB(anchor.dx, anchor.dy, anchor.dx + w, anchor.dy + h);

      case _DragHandle.top:
        final anchorY = start.bottom;
        final desiredH = anchorY - (start.top + delta.dy);
        final maxW =
            2.0 *
            math.min<double>(
              start.center.dx - bounds.left,
              bounds.right - start.center.dx,
            );
        final w = fitWidth(desiredH * ratio, maxW, anchorY - bounds.top);
        final h = w / ratio;
        return Rect.fromLTRB(
          start.center.dx - w / 2,
          anchorY - h,
          start.center.dx + w / 2,
          anchorY,
        );

      case _DragHandle.bottom:
        final anchorY = start.top;
        final desiredH = (start.bottom + delta.dy) - anchorY;
        final maxW =
            2.0 *
            math.min<double>(
              start.center.dx - bounds.left,
              bounds.right - start.center.dx,
            );
        final w = fitWidth(desiredH * ratio, maxW, bounds.bottom - anchorY);
        final h = w / ratio;
        return Rect.fromLTRB(
          start.center.dx - w / 2,
          anchorY,
          start.center.dx + w / 2,
          anchorY + h,
        );

      case _DragHandle.left:
        final anchorX = start.right;
        final desiredW = anchorX - (start.left + delta.dx);
        final maxH =
            2.0 *
            math.min<double>(
              start.center.dy - bounds.top,
              bounds.bottom - start.center.dy,
            );
        final w = fitWidth(desiredW, anchorX - bounds.left, maxH);
        final h = w / ratio;
        return Rect.fromLTRB(
          anchorX - w,
          start.center.dy - h / 2,
          anchorX,
          start.center.dy + h / 2,
        );

      case _DragHandle.right:
        final anchorX = start.left;
        final desiredW = (start.right + delta.dx) - anchorX;
        final maxH =
            2.0 *
            math.min<double>(
              start.center.dy - bounds.top,
              bounds.bottom - start.center.dy,
            );
        final w = fitWidth(desiredW, bounds.right - anchorX, maxH);
        final h = w / ratio;
        return Rect.fromLTRB(
          anchorX,
          start.center.dy - h / 2,
          anchorX + w,
          start.center.dy + h / 2,
        );

      case _DragHandle.none:
      case _DragHandle.move:
        return start;
    }
  }

  void _onPanEnd(DragEndDetails _) {
    _activeHandle = _DragHandle.none;
  }

  Future<void> _exportCropped() async {
    final img = _image;
    if (img == null || _imageRect.isEmpty || _cropRect.isEmpty || _saving) {
      return;
    }
    setState(() => _saving = true);

    try {
      final rotSize = _rotatedImageSize(img);
      final nx = ((_cropRect.left - _imageRect.left) / _imageRect.width)
          .clamp(0.0, 1.0);
      final ny = ((_cropRect.top - _imageRect.top) / _imageRect.height)
          .clamp(0.0, 1.0);
      final nw = (_cropRect.width / _imageRect.width).clamp(0.001, 1.0 - nx);
      final nh = (_cropRect.height / _imageRect.height).clamp(0.001, 1.0 - ny);

      final srcW = nw * rotSize.width;
      final srcH = nh * rotSize.height;

      const maxDim = 1080.0;
      double outW = srcW;
      double outH = srcH;
      if (outW > maxDim || outH > maxDim) {
        if (outW >= outH) {
          outH = outH * (maxDim / outW);
          outW = maxDim;
        } else {
          outW = outW * (maxDim / outH);
          outH = maxDim;
        }
      }
      final targetW = math.max(1, outW.round());
      final targetH = math.max(1, outH.round());
      final scale = targetW / srcW;

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.scale(scale, scale);
      canvas.translate(-nx * rotSize.width, -ny * rotSize.height);
      _applyQuarterTurnTransform(
        canvas,
        img.width.toDouble(),
        img.height.toDouble(),
        _quarterTurns,
      );
      canvas.drawImage(
        img,
        Offset.zero,
        Paint()..filterQuality = FilterQuality.high,
      );

      final picture = recorder.endRecording();
      final croppedImage = await picture.toImage(targetW, targetH);
      final byteData = await croppedImage.toByteData(
        format: ui.ImageByteFormat.png,
      );
      croppedImage.dispose();
      picture.dispose();

      if (byteData == null) {
        throw Exception('Failed to encode cropped image');
      }

      final outFile = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}spyce_crop_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await outFile.writeAsBytes(byteData.buffer.asUint8List(), flush: true);

      if (!mounted) return;
      Navigator.of(context).pop<File?>(outFile);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not crop photo: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final img = _image;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            // Top bar: Cancel · Title · Done/Save/Send
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  TextButton(
                    onPressed: _saving ? null : () => Navigator.of(context).pop(),
                    child: const Text(
                      'Cancel',
                      style: TextStyle(
                        color: SpyceColors.dark100,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      widget.title,
                      textAlign: TextAlign.center,
                      style: GoogleFonts.dmSans(
                        color: SpyceColors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  FilledButton(
                    onPressed: (_saving || img == null) ? null : _exportCropped,
                    style: FilledButton.styleFrom(
                      backgroundColor: SpyceColors.flame,
                      foregroundColor: SpyceColors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 8,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                    child: _saving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : Text(
                            widget.confirmLabel,
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 14,
                            ),
                          ),
                  ),
                ],
              ),
            ),

            // Interactive crop canvas with draggable 4 edges & 4 corners
            Expanded(
              child: _loadError != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          _loadError!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: SpyceColors.dark100),
                        ),
                      ),
                    )
                  : img == null
                  ? const Center(
                      child: CircularProgressIndicator(
                        color: SpyceColors.flame,
                      ),
                    )
                  : LayoutBuilder(
                      builder: (context, constraints) {
                        final size = Size(
                          constraints.maxWidth,
                          constraints.maxHeight,
                        );
                        if (!_initializedLayout || _viewportSize != size) {
                          _initLayout(size);
                        }
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanStart: _onPanStart,
                          onPanUpdate: _onPanUpdate,
                          onPanEnd: _onPanEnd,
                          child: ClipRect(
                            child: CustomPaint(
                              size: size,
                              painter: _CropCanvasPainter(
                                image: img,
                                imageRect: _imageRect,
                                cropRect: _cropRect,
                                quarterTurns: _quarterTurns,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),

            // Bottom controls: Free / 4:5 / 3:4 / 1:1 + Rotate 90°
            Container(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              decoration: const BoxDecoration(
                color: SpyceColors.dark950,
                border: Border(
                  top: BorderSide(color: SpyceColors.dark700, width: 0.7),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      for (final p in _presets) ...[
                        _RatioChip(
                          label: p.label,
                          selected: _selectedRatio == p.ratio,
                          onTap: () => _selectRatio(p.ratio),
                        ),
                        const SizedBox(width: 8),
                      ],
                      IconButton(
                        tooltip: 'Rotate 90°',
                        onPressed: img == null ? null : _rotate90,
                        icon: const Icon(
                          Icons.rotate_right_rounded,
                          color: SpyceColors.white,
                          size: 22,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Drag edges or corners to crop · Drag inside to move',
                    style: GoogleFonts.dmSans(
                      color: SpyceColors.dark200,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void _applyQuarterTurnTransform(
  Canvas canvas,
  double imgW,
  double imgH,
  int quarterTurns,
) {
  switch (quarterTurns % 4) {
    case 1:
      canvas.translate(imgH, 0);
      canvas.rotate(math.pi / 2);
    case 2:
      canvas.translate(imgW, imgH);
      canvas.rotate(math.pi);
    case 3:
      canvas.translate(0, imgW);
      canvas.rotate(-math.pi / 2);
    default:
      break;
  }
}

class _RatioChip extends StatelessWidget {
  const _RatioChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? SpyceColors.flameDim : SpyceColors.dark800,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: selected ? SpyceColors.flame : SpyceColors.dark500,
          ),
        ),
        child: Text(
          label,
          style: GoogleFonts.dmSans(
            color: selected ? SpyceColors.flameSoft : SpyceColors.dark100,
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class _CropCanvasPainter extends CustomPainter {
  const _CropCanvasPainter({
    required this.image,
    required this.imageRect,
    required this.cropRect,
    required this.quarterTurns,
  });

  final ui.Image image;
  final Rect imageRect;
  final Rect cropRect;
  final int quarterTurns;

  @override
  void paint(Canvas canvas, Size size) {
    // 1) Draw rotated full image fitted inside imageRect
    final imgW = image.width.toDouble();
    final imgH = image.height.toDouble();
    final rotW = quarterTurns.isOdd ? imgH : imgW;
    final rotH = quarterTurns.isOdd ? imgW : imgH;

    canvas.save();
    canvas.translate(imageRect.left, imageRect.top);
    canvas.scale(imageRect.width / rotW, imageRect.height / rotH);
    _applyQuarterTurnTransform(canvas, imgW, imgH, quarterTurns);
    canvas.drawImage(
      image,
      Offset.zero,
      Paint()..filterQuality = FilterQuality.medium,
    );
    canvas.restore();

    // 2) Darkened scrim outside cropRect
    final overlayPath = Path.combine(
      PathOperation.difference,
      Path()..addRect(Offset.zero & size),
      Path()..addRect(cropRect),
    );
    canvas.drawPath(
      overlayPath,
      Paint()..color = Colors.black.withValues(alpha: 0.66),
    );

    // 3) Rule-of-thirds grid inside cropRect
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.24)
      ..strokeWidth = 0.8;
    for (var i = 1; i <= 2; i++) {
      final x = cropRect.left + cropRect.width * i / 3;
      final y = cropRect.top + cropRect.height * i / 3;
      canvas.drawLine(
        Offset(x, cropRect.top),
        Offset(x, cropRect.bottom),
        gridPaint,
      );
      canvas.drawLine(
        Offset(cropRect.left, y),
        Offset(cropRect.right, y),
        gridPaint,
      );
    }

    // 4) Crisp frame border
    canvas.drawRect(
      cropRect,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.85)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );

    // 5) 4 visible edge grab bars (top, bottom, left, right)
    final edgeBarPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round;
    final edgeBarH = math.min(24.0, cropRect.width * 0.22);
    final edgeBarV = math.min(24.0, cropRect.height * 0.22);
    // Top & bottom edge handles
    canvas.drawLine(
      Offset(cropRect.center.dx - edgeBarH / 2, cropRect.top),
      Offset(cropRect.center.dx + edgeBarH / 2, cropRect.top),
      edgeBarPaint,
    );
    canvas.drawLine(
      Offset(cropRect.center.dx - edgeBarH / 2, cropRect.bottom),
      Offset(cropRect.center.dx + edgeBarH / 2, cropRect.bottom),
      edgeBarPaint,
    );
    // Left & right edge handles
    canvas.drawLine(
      Offset(cropRect.left, cropRect.center.dy - edgeBarV / 2),
      Offset(cropRect.left, cropRect.center.dy + edgeBarV / 2),
      edgeBarPaint,
    );
    canvas.drawLine(
      Offset(cropRect.right, cropRect.center.dy - edgeBarV / 2),
      Offset(cropRect.right, cropRect.center.dy + edgeBarV / 2),
      edgeBarPaint,
    );

    // 6) 4 corner accent brackets
    final len = math.min(
      20.0,
      math.min(cropRect.width, cropRect.height) * 0.25,
    );
    final cornerPaint = Paint()
      ..color = SpyceColors.flame
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.4
      ..strokeCap = StrokeCap.round;

    // Top-left
    canvas.drawLine(
      Offset(cropRect.left, cropRect.top + len),
      Offset(cropRect.left, cropRect.top),
      cornerPaint,
    );
    canvas.drawLine(
      Offset(cropRect.left, cropRect.top),
      Offset(cropRect.left + len, cropRect.top),
      cornerPaint,
    );
    // Top-right
    canvas.drawLine(
      Offset(cropRect.right - len, cropRect.top),
      Offset(cropRect.right, cropRect.top),
      cornerPaint,
    );
    canvas.drawLine(
      Offset(cropRect.right, cropRect.top),
      Offset(cropRect.right, cropRect.top + len),
      cornerPaint,
    );
    // Bottom-left
    canvas.drawLine(
      Offset(cropRect.left, cropRect.bottom - len),
      Offset(cropRect.left, cropRect.bottom),
      cornerPaint,
    );
    canvas.drawLine(
      Offset(cropRect.left, cropRect.bottom),
      Offset(cropRect.left + len, cropRect.bottom),
      cornerPaint,
    );
    // Bottom-right
    canvas.drawLine(
      Offset(cropRect.right - len, cropRect.bottom),
      Offset(cropRect.right, cropRect.bottom),
      cornerPaint,
    );
    canvas.drawLine(
      Offset(cropRect.right, cropRect.bottom),
      Offset(cropRect.right, cropRect.bottom - len),
      cornerPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _CropCanvasPainter oldDelegate) {
    return oldDelegate.image != image ||
        oldDelegate.imageRect != imageRect ||
        oldDelegate.cropRect != cropRect ||
        oldDelegate.quarterTurns != quarterTurns;
  }
}
