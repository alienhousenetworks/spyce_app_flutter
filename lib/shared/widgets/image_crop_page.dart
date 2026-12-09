import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/theme/spyce_colors.dart';

/// Opens a full-screen interactive image cropper (pinch to zoom, drag to pan,
/// aspect ratio presets). Returns the cropped temporary [File], or `null` if
/// the user cancels.
Future<File?> showImageCropper(
  BuildContext context, {
  required File imageFile,
  String title = 'Crop photo',
  String confirmLabel = 'Done',
  double? initialAspectRatio = 4 / 5,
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

  /// Null means "Original" image aspect ratio.
  final double? ratio;
}

class ImageCropPage extends StatefulWidget {
  const ImageCropPage({
    super.key,
    required this.imageFile,
    this.title = 'Crop photo',
    this.confirmLabel = 'Done',
    this.initialAspectRatio = 4 / 5,
  });

  final File imageFile;
  final String title;
  final String confirmLabel;

  /// Null uses the image's original aspect ratio.
  final double? initialAspectRatio;

  @override
  State<ImageCropPage> createState() => _ImageCropPageState();
}

class _ImageCropPageState extends State<ImageCropPage> {
  static const _presets = <_AspectPreset>[
    _AspectPreset('4:5', 4 / 5),
    _AspectPreset('3:4', 3 / 4),
    _AspectPreset('1:1', 1.0),
    _AspectPreset('Original', null),
  ];

  ui.Image? _image;
  String? _loadError;
  bool _saving = false;

  late double? _selectedRatio;
  double _scale = 1.0;
  Offset _offset = Offset.zero;
  Size _viewportSize = Size.zero;
  bool _initializedLayout = false;

  // Gesture tracking
  double _startScale = 1.0;
  Offset _startOffset = Offset.zero;
  Offset _startFocal = Offset.zero;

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
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadError = 'Could not load image for cropping.');
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  double get _effectiveRatio {
    if (_selectedRatio != null && _selectedRatio! > 0) {
      return _selectedRatio!;
    }
    final img = _image;
    if (img == null || img.height == 0) return 4 / 5;
    return img.width / img.height;
  }

  Rect _computeCropRect(Size viewport) {
    const padH = 22.0;
    const padV = 22.0;
    final availW = math.max(1.0, viewport.width - padH * 2);
    final availH = math.max(1.0, viewport.height - padV * 2);
    final ratio = _effectiveRatio;

    double w = availW;
    double h = w / ratio;
    if (h > availH) {
      h = availH;
      w = h * ratio;
    }
    final left = (viewport.width - w) / 2;
    final top = (viewport.height - h) / 2;
    return Rect.fromLTWH(left, top, w, h);
  }

  double _minScaleFor(ui.Image img, Rect cropRect) {
    return math.max(cropRect.width / img.width, cropRect.height / img.height);
  }

  Offset _clampOffset(
    Offset offset,
    double scale,
    ui.Image img,
    Rect cropRect,
  ) {
    final scaledW = img.width * scale;
    final scaledH = img.height * scale;

    // Image left/top in viewport coordinates:
    // imgLeft = cropRect.center.dx - scaledW / 2 + offset.dx
    // Keep image covering cropRect completely on all 4 sides.
    final maxDx = math.max(0.0, (scaledW - cropRect.width) / 2);
    final maxDy = math.max(0.0, (scaledH - cropRect.height) / 2);
    return Offset(
      offset.dx.clamp(-maxDx, maxDx),
      offset.dy.clamp(-maxDy, maxDy),
    );
  }

  void _resetTransformFor(Size viewport) {
    final img = _image;
    if (img == null || viewport.isEmpty) return;
    final cropRect = _computeCropRect(viewport);
    final minScale = _minScaleFor(img, cropRect);
    _viewportSize = viewport;
    _scale = minScale;
    _offset = Offset.zero;
    _initializedLayout = true;
  }

  void _selectRatio(double? ratio) {
    final img = _image;
    setState(() {
      _selectedRatio = ratio;
      if (img != null && !_viewportSize.isEmpty) {
        final cropRect = _computeCropRect(_viewportSize);
        final minScale = _minScaleFor(img, cropRect);
        _scale = minScale;
        _offset = Offset.zero;
      }
    });
  }

  void _onScaleStart(ScaleStartDetails details) {
    _startScale = _scale;
    _startOffset = _offset;
    _startFocal = details.localFocalPoint;
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    final img = _image;
    if (img == null || _viewportSize.isEmpty) return;
    final cropRect = _computeCropRect(_viewportSize);
    final minScale = _minScaleFor(img, cropRect);
    final maxScale = minScale * 5.0;

    final nextScale = (_startScale * details.scale).clamp(minScale, maxScale);
    final scaleRatio = nextScale / _startScale;

    // Keep the point under the user's fingers stationary while zooming + panning.
    final focalFromCenter = _startFocal - cropRect.center;
    final delta = details.localFocalPoint - _startFocal;
    final rawOffset =
        (_startOffset - focalFromCenter) * scaleRatio + focalFromCenter + delta;

    setState(() {
      _scale = nextScale;
      _offset = _clampOffset(rawOffset, nextScale, img, cropRect);
    });
  }

  Future<void> _exportCropped() async {
    final img = _image;
    if (img == null || _viewportSize.isEmpty || _saving) return;
    setState(() => _saving = true);

    try {
      final cropRect = _computeCropRect(_viewportSize);
      final scaledW = img.width * _scale;
      final scaledH = img.height * _scale;
      final imgLeft = cropRect.center.dx - scaledW / 2 + _offset.dx;
      final imgTop = cropRect.center.dy - scaledH / 2 + _offset.dy;

      final srcLeft = ((cropRect.left - imgLeft) / _scale)
          .clamp(0.0, img.width.toDouble() - 1);
      final srcTop = ((cropRect.top - imgTop) / _scale)
          .clamp(0.0, img.height.toDouble() - 1);
      final srcW = (cropRect.width / _scale)
          .clamp(1.0, img.width.toDouble() - srcLeft);
      final srcH = (cropRect.height / _scale)
          .clamp(1.0, img.height.toDouble() - srcTop);
      final srcRect = Rect.fromLTWH(srcLeft, srcTop, srcW, srcH);

      // Cap output longest side to 1080px for crisp quality & fast upload.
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

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      canvas.drawImageRect(
        img,
        srcRect,
        Rect.fromLTWH(0, 0, targetW.toDouble(), targetH.toDouble()),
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
            // Top bar: Cancel · Title · Done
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

            // Interactive crop canvas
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
                          _resetTransformFor(size);
                        }
                        final cropRect = _computeCropRect(size);
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onScaleStart: _onScaleStart,
                          onScaleUpdate: _onScaleUpdate,
                          child: ClipRect(
                            child: CustomPaint(
                              size: size,
                              painter: _CropCanvasPainter(
                                image: img,
                                cropRect: cropRect,
                                scale: _scale,
                                offset: _offset,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),

            // Bottom controls: aspect ratio pills + Reset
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
                        tooltip: 'Reset crop',
                        onPressed: img == null
                            ? null
                            : () => setState(
                                () => _resetTransformFor(_viewportSize),
                              ),
                        icon: const Icon(
                          Icons.refresh_rounded,
                          color: SpyceColors.dark100,
                          size: 20,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Pinch to zoom · Drag to adjust',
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
    required this.cropRect,
    required this.scale,
    required this.offset,
  });

  final ui.Image image;
  final Rect cropRect;
  final double scale;
  final Offset offset;

  @override
  void paint(Canvas canvas, Size size) {
    // 1) Draw transformed photo
    final scaledW = image.width * scale;
    final scaledH = image.height * scale;
    final imgLeft = cropRect.center.dx - scaledW / 2 + offset.dx;
    final imgTop = cropRect.center.dy - scaledH / 2 + offset.dy;
    final dstRect = Rect.fromLTWH(imgLeft, imgTop, scaledW, scaledH);
    final srcRect = Rect.fromLTWH(
      0,
      0,
      image.width.toDouble(),
      image.height.toDouble(),
    );
    canvas.drawImageRect(
      image,
      srcRect,
      dstRect,
      Paint()..filterQuality = FilterQuality.medium,
    );

    // 2) Darkened scrim outside crop frame
    final overlayPath = Path.combine(
      PathOperation.difference,
      Path()..addRect(Offset.zero & size),
      Path()..addRRect(
        RRect.fromRectAndRadius(cropRect, const Radius.circular(12)),
      ),
    );
    canvas.drawPath(
      overlayPath,
      Paint()..color = Colors.black.withValues(alpha: 0.66),
    );

    // 3) Subtle 3x3 rule-of-thirds grid lines
    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.22)
      ..strokeWidth = 0.8;
    for (var i = 1; i <= 2; i++) {
      final x = cropRect.left + cropRect.width * i / 3;
      final y = cropRect.top + cropRect.height * i / 3;
      canvas.drawLine(Offset(x, cropRect.top), Offset(x, cropRect.bottom), gridPaint);
      canvas.drawLine(Offset(cropRect.left, y), Offset(cropRect.right, y), gridPaint);
    }

    // 4) Crisp frame border
    canvas.drawRRect(
      RRect.fromRectAndRadius(cropRect, const Radius.circular(12)),
      Paint()
        ..color = Colors.white.withValues(alpha: 0.85)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );

    // 5) Corner accent brackets
    const len = 20.0;
    final cornerPaint = Paint()
      ..color = SpyceColors.flame
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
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
        oldDelegate.cropRect != cropRect ||
        oldDelegate.scale != scale ||
        oldDelegate.offset != offset;
  }
}
