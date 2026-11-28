import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import 'scanline_flood_fill.dart';

enum CanvasTool { bucket, brush, eraser, hand }

class ColoringCanvasController extends ChangeNotifier {
  final int width;
  final int height;
  final Uint8List contourMask;
  final Uint8List colorIndexMap;
  final List<Color> palette;
  final VoidCallback? onIncorrectColorSpot;
  bool strictSpotMatching;
  bool _showUnderlight;

  Offset? previousBrushPos;

  bool get showUnderlight => _showUnderlight;

  set showUnderlight(bool value) {
    if (_showUnderlight != value) {
      _showUnderlight = value;
      notifyListeners();
    }
  }

  double underlightOpacity;
  ui.Image? _underlightImage;

  ui.Image? get underlightImage => _underlightImage;

  ui.Image? _contourImage;

  ui.Image? get contourImage => _contourImage;

  late Uint32List _pixelBuffer;
  final List<List<(int, int, int, int)>> _undoStack = [];
  final List<List<(int, int, int, int)>> _redoStack = [];

  static const int _maxHistory = 15;
  static const int _white = 0xFFFFFFFF;

  ui.Image? _renderedImage;

  ui.Image? get renderedImage => _renderedImage;

  bool _isDecoding = false;
  bool _rasterDirty = false;
  bool _disposed = false;

  int _paintColor = 0;

  CanvasTool currentTool = CanvasTool.brush;
  int currentColorIdx = 0;
  double _strokeRadius = 8.0;

  double get strokeRadius => _strokeRadius;

  set strokeRadius(double value) {
    if (_strokeRadius != value) {
      _strokeRadius = value;
      notifyListeners();
    }
  }

  ColoringCanvasController({
    required this.width,
    required this.height,
    required this.contourMask,
    required this.colorIndexMap,
    this.palette = const [],
    this.strictSpotMatching = true,
    this._showUnderlight = false,
    this.underlightOpacity = 0.35,
    this.onIncorrectColorSpot,
    Uint32List? initialPixelBuffer,
  }) {
    if (initialPixelBuffer != null) {
      _pixelBuffer = Uint32List.fromList(initialPixelBuffer);
    } else {
      final len = width * height;
      _pixelBuffer = Uint32List(len);
      for (int i = 0; i < len; i++) {
        _pixelBuffer[i] = _makeEdgeColor(contourMask[i]);
      }
    }
    _rebuildRasterImage();
    _buildUnderlightImage();
    _buildContourImage();
  }

  static int _makeEdgeColor(int byte) {
    int byteInverse = 255 - byte;
    return (byteInverse) |
        (byteInverse << 8) |
        (byteInverse << 16) |
        (255 << 24);
  }

  bool get canUndo => _undoStack.isNotEmpty;

  bool get canRedo => _redoStack.isNotEmpty;

  Uint32List get pixelBuffer => _pixelBuffer;

  @override
  void dispose() {
    _disposed = true;
    _renderedImage?.dispose();
    _underlightImage?.dispose();
    _contourImage?.dispose();
    super.dispose();
  }

  Uint8List generateCompositePng() {
    final image = img.Image(width: width, height: height);
    final ink = img.ColorRgba8(0, 0, 0, 255);
    for (int y = 0; y < height; y++) {
      for (int x = 0; x < width; x++) {
        final idx = index(x, y);
        if (contourMask[idx] == 255) {
          image.setPixel(x, y, ink);
        } else {
          final argb = _pixelBuffer[idx];
          final a = (argb >> 24) & 0xFF;
          final r = (argb >> 16) & 0xFF;
          final g = (argb >> 8) & 0xFF;
          final b = argb & 0xFF;
          image.setPixel(x, y, img.ColorRgba8(r, g, b, a));
        }
      }
    }
    return Uint8List.fromList(img.encodePng(image));
  }

  void _beginStroke() {
    _redoStack.clear();
    if (_undoStack.length >= _maxHistory) {
      _undoStack.removeAt(0);
    }
    _undoStack.add(<(int, int, int, int)>[]);
    if (palette.isNotEmpty && currentColorIdx < palette.length) {
      _paintColor = palette[currentColorIdx].toARGB32();
    }
  }

  void _saveUndoState(int x, int y, int prevColor, int newColor) {
    _undoStack.last.add((x, y, prevColor, newColor));
  }

  void undo() {
    if (!canUndo) return;
    final changes = _undoStack.removeLast();
    _redoStack.add(convertUndoAndRedo(changes));

    applyChanges(changes);
    _rebuildRasterImage();
  }

  List<(int, int, int, int)> convertUndoAndRedo(
    List<(int, int, int, int)> undoList,
  ) {
    return undoList.map((el) => (el.$1, el.$2, el.$4, el.$3)).toList();
  }

  void redo() {
    if (!canRedo) return;
    final changes = _redoStack.removeLast();
    _undoStack.add(convertUndoAndRedo(changes));

    applyChanges(changes);
    _rebuildRasterImage();
  }

  void resetCanvas() {
    _beginStroke();

    for (int y = 0; y < height; y++) {
      for (int x = 0; x < width; x++) {
        final idx = index(x, y);

        final newColor = _makeEdgeColor(contourMask[idx]);
        final prev = _pixelBuffer[idx];
        if (prev == newColor) continue;

        _saveUndoState(x, y, prev, newColor);
        _pixelBuffer[idx] = newColor;
      }
    }

    if (_undoStack.last.isEmpty) _undoStack.removeLast();
    _rebuildRasterImage();
  }

  void applyChanges(List<(int, int, int, int)> changes) {
    for (int i = changes.length - 1; i >= 0; i--) {
      final (x, y, prevColor, _) = changes[i];
      _pixelBuffer[index(x, y)] = prevColor;
    }
  }

  bool _isWrongSpot(Offset localPos) {
    if (!strictSpotMatching || palette.isEmpty) return false;
    final x = localPos.dx.toInt().clamp(0, width - 1);
    final y = localPos.dy.toInt().clamp(0, height - 1);
    return colorIndexMap[index(x, y)] != currentColorIdx;
  }

  void onPointerDown(Offset localPos, bool isTap) {
    if (currentTool == CanvasTool.hand) return;
    if (currentTool == CanvasTool.bucket) {
      if (_isWrongSpot(localPos)) {
        onIncorrectColorSpot?.call();
        return;
      }
      _beginStroke();
      _applyBucket(localPos);
      if (_undoStack.last.isEmpty) _undoStack.removeLast();
    } else if (currentTool == CanvasTool.brush) {
      if (_isWrongSpot(localPos)) {
        onIncorrectColorSpot?.call();
      }
      _beginStroke();
      _applyBrush(localPos, isTap);
    } else {
      _beginStroke();
      _applyEraser(localPos, isTap);
    }
  }

  void onPointerMove(Offset localPos) {
    if (currentTool == CanvasTool.brush) {
      _applyBrush(localPos, false);
    } else if (currentTool == CanvasTool.eraser) {
      _applyEraser(localPos, false);
    }
  }

  void onPointerUp() {
    previousBrushPos = null;
    if (_undoStack.isNotEmpty && _undoStack.last.isEmpty) {
      _undoStack.removeLast();
    }
    if (_rasterDirty) _rebuildRasterImage();
  }

  void _applyBucket(Offset pos) {
    final x = pos.dx.toInt().clamp(0, width - 1);
    final y = pos.dy.toInt().clamp(0, height - 1);

    final modified = ScanlineFloodFill.fill(
      colorIndexMap: colorIndexMap,
      contourMask: contourMask,
      width: width,
      height: height,
      startX: x,
      startY: y,
      fillIdx: currentColorIdx,
      colorPixel: colorPixel,
    );

    if (modified) {
      _rebuildRasterImage();
    }
  }

  bool _needsInterpolation(int cx, int cy) {
    final prev = previousBrushPos;
    if (prev == null) return false;
    final dx = cx - prev.dx.toInt();
    final dy = cy - prev.dy.toInt();
    final r = strokeRadius.toInt();

    return dx * dx + dy * dy > (r * r) ~/ 4;
  }

  void _applyBrush(Offset pos, bool isTap) {
    final cx = pos.dx.toInt();
    final cy = pos.dy.toInt();

    bool modified = _applyBrushPoint(cx, cy);
    if (_needsInterpolation(cx, cy)) {
      modified = _applyBrushRectangle(cx, cy) || modified;
    }

    if (!isTap) {
      previousBrushPos = pos;
    }

    if (modified) {
      _rebuildRasterImage();
    }
  }

  void _applyEraser(Offset pos, bool isTap) {
    final x = pos.dx.toInt();
    final y = pos.dy.toInt();

    bool modified = _applyEraserPoint(x, y);
    if (_needsInterpolation(x, y)) {
      modified = _applyEraserRectangle(x, y) || modified;
    }

    if (!isTap) {
      previousBrushPos = pos;
    }

    if (modified) {
      _rebuildRasterImage();
    }
  }

  bool _applyRectangle(int cx, int cy, bool Function(int, int) op) {
    final helper = RectangleBrushHelper(
      cx: cx,
      cy: cy,
      px: previousBrushPos!.dx.toInt(),
      py: previousBrushPos!.dy.toInt(),
      radius: strokeRadius.toInt(),
    );

    var (xMin, yMin, xMax, yMax) = helper.getBounds();
    xMin = max(0, xMin);
    yMin = max(0, yMin);
    xMax = min(width - 1, xMax);
    yMax = min(height - 1, yMax);

    bool modified = false;

    for (int y = yMin; y <= yMax; ++y) {
      for (int x = xMin; x <= xMax; ++x) {
        if (helper.isInside(x, y)) {
          modified = op(x, y) || modified;
        }
      }
    }

    return modified;
  }

  bool _applyCircle(int cx, int cy, bool Function(int, int) op) {
    final r = strokeRadius.toInt();
    final rSquared = r * r;

    bool modified = false;

    final yStart = max(-r, -cy);
    final yEnd = min(r, height - 1 - cy);

    for (int dy = yStart; dy <= yEnd; dy++) {
      final span = sqrt((rSquared - dy * dy).toDouble()).toInt();
      final xStart = max(cx - span, 0);
      final xEnd = min(cx + span, width - 1);
      final py = cy + dy;

      for (int px = xStart; px <= xEnd; px++) {
        modified = op(px, py) || modified;
      }
    }

    return modified;
  }

  bool _applyBrushRectangle(int cx, int cy) =>
      _applyRectangle(cx, cy, colorPixel);

  bool _applyBrushPoint(int cx, int cy) => _applyCircle(cx, cy, colorPixel);

  bool _applyEraserRectangle(int cx, int cy) =>
      _applyRectangle(cx, cy, erasePixel);

  bool _applyEraserPoint(int cx, int cy) => _applyCircle(cx, cy, erasePixel);

  void _rebuildRasterImage() {
    _rasterDirty = true;
    if (_isDecoding || _disposed) return;
    _isDecoding = true;
    _rasterDirty = false;
    final bytes = Uint8List.fromList(
      _pixelBuffer.buffer.asUint8List(
        _pixelBuffer.offsetInBytes,
        _pixelBuffer.lengthInBytes,
      ),
    );

    ui.decodeImageFromPixels(bytes, width, height, ui.PixelFormat.bgra8888, (
      ui.Image image,
    ) {
      _isDecoding = false;
      if (_disposed) {
        image.dispose();
        return;
      }
      final old = _renderedImage;
      _renderedImage = image;
      old?.dispose();
      notifyListeners();
      if (_rasterDirty) _rebuildRasterImage();
    });
  }

  void _buildUnderlightImage() {
    if (palette.isEmpty) return;

    final paletteArgb = palette.map((c) => c.toARGB32()).toList();
    final pixels = Uint32List(width * height);

    for (int i = 0; i < pixels.length; i++) {
      final spotIdx = colorIndexMap[i];

      if (spotIdx < paletteArgb.length && contourMask[i] != 255) {
        pixels[i] = paletteArgb[spotIdx] | 0xFF000000;
      }
    }

    ui.decodeImageFromPixels(
      pixels.buffer.asUint8List(),
      width,
      height,
      ui.PixelFormat.bgra8888,
      (ui.Image image) {
        if (_disposed) {
          image.dispose();
          return;
        }
        _underlightImage = image;
        notifyListeners();
      },
    );
  }

  void _buildContourImage() {
    final pixels = Uint32List(width * height);

    for (int i = 0; i < pixels.length; i++) {
      if (contourMask[i] == 255) {
        pixels[i] = 0xFF000000;
      }
    }

    ui.decodeImageFromPixels(
      pixels.buffer.asUint8List(),
      width,
      height,
      ui.PixelFormat.bgra8888,
      (ui.Image image) {
        if (_disposed) {
          image.dispose();
          return;
        }
        _contourImage = image;
        notifyListeners();
      },
    );
  }

  bool colorPixel(int x, int y) {
    final idx = index(x, y);
    final paintColor = _paintColor;

    if (contourMask[idx] == 255 ||
        colorIndexMap[idx] != currentColorIdx ||
        _pixelBuffer[idx] == paintColor) {
      return false;
    }

    _saveUndoState(x, y, _pixelBuffer[idx], paintColor);
    _pixelBuffer[idx] = paintColor;
    return true;
  }

  bool erasePixel(int x, int y) {
    final idx = index(x, y);

    if (contourMask[idx] == 255 || _pixelBuffer[idx] == _white) {
      return false;
    }

    _saveUndoState(x, y, _pixelBuffer[idx], _white);
    _pixelBuffer[idx] = _white;
    return true;
  }

  int index(int x, int y) {
    return y * width + x;
  }
}

/// CustomPainter rendering both the paint raster and the overlayed contour lines.
class DoodlePainter extends CustomPainter {
  final ui.Image? paintLayer;
  final ui.Image? underlightImage;
  final ui.Image? contourImage;
  final bool showUnderlight;
  final double underlightOpacity;
  final int canvasWidth;
  final int canvasHeight;

  DoodlePainter({
    required this.paintLayer,
    this.underlightImage,
    this.contourImage,
    this.showUnderlight = false,
    this.underlightOpacity = 0.35,
    required this.canvasWidth,
    required this.canvasHeight,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final srcRect = Rect.fromLTWH(
      0,
      0,
      canvasWidth.toDouble(),
      canvasHeight.toDouble(),
    );
    final dstRect = Rect.fromLTWH(0, 0, size.width, size.height);
    final pixelPaint = Paint()..filterQuality = FilterQuality.none;

    // 1. Draw user's colored pixel layer underneath
    if (paintLayer != null) {
      canvas.drawImageRect(paintLayer!, srcRect, dstRect, pixelPaint);
    }

    // 2. Draw underlight hint layer if enabled
    if (showUnderlight && underlightImage != null) {
      final hintPaint = Paint()
        ..filterQuality = FilterQuality.none
        ..color = Color.fromRGBO(255, 255, 255, underlightOpacity);
      canvas.drawImageRect(underlightImage!, srcRect, dstRect, hintPaint);
    }

    if (contourImage != null) {
      canvas.drawImageRect(contourImage!, srcRect, dstRect, pixelPaint);
    }
  }

  @override
  bool shouldRepaint(covariant DoodlePainter oldDelegate) =>
      oldDelegate.paintLayer != paintLayer ||
      oldDelegate.underlightImage != underlightImage ||
      oldDelegate.contourImage != contourImage ||
      oldDelegate.showUnderlight != showUnderlight ||
      oldDelegate.underlightOpacity != underlightOpacity;
}

/// Interactive Canvas Widget supporting multi-touch zoom, pan, and drawing tools.
class InteractiveColoringCanvas extends StatefulWidget {
  final ColoringCanvasController controller;

  const InteractiveColoringCanvas({super.key, required this.controller});

  @override
  State<InteractiveColoringCanvas> createState() =>
      _InteractiveColoringCanvasState();
}

class _InteractiveColoringCanvasState extends State<InteractiveColoringCanvas> {
  final TransformationController _transformController =
      TransformationController();

  @override
  void dispose() {
    _transformController.dispose();
    super.dispose();
  }

  Offset _toCanvasCoordinates(Offset localPos, Size boxSize) {
    final scaleX = widget.controller.width / boxSize.width;
    final scaleY = widget.controller.height / boxSize.height;
    return Offset(localPos.dx * scaleX, localPos.dy * scaleY);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final isHand = widget.controller.currentTool == CanvasTool.hand;

        return InteractiveViewer(
          transformationController: _transformController,
          boundaryMargin: const EdgeInsets.all(double.infinity),
          minScale: 0.2,
          maxScale: 8.0,
          panEnabled: true,
          scaleEnabled: true,
          child: Container(
            color: Colors.transparent,
            alignment: Alignment.center,
            child: AspectRatio(
              aspectRatio: widget.controller.width / widget.controller.height,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final boxSize = constraints.biggest;
                  return IgnorePointer(
                    ignoring: isHand,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapDown: (details) => widget.controller.onPointerDown(
                        _toCanvasCoordinates(details.localPosition, boxSize),
                        true,
                      ),
                      onPanStart: (details) => widget.controller.onPointerDown(
                        _toCanvasCoordinates(details.localPosition, boxSize),
                        false,
                      ),
                      onPanUpdate: (details) => widget.controller.onPointerMove(
                        _toCanvasCoordinates(details.localPosition, boxSize),
                      ),
                      onPanEnd: (_) => widget.controller.onPointerUp(),
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: DoodlePainter(
                            paintLayer: widget.controller.renderedImage,
                            underlightImage: widget.controller.underlightImage,
                            contourImage: widget.controller.contourImage,
                            showUnderlight: widget.controller.showUnderlight,
                            underlightOpacity:
                                widget.controller.underlightOpacity,
                            canvasWidth: widget.controller.width,
                            canvasHeight: widget.controller.height,
                          ),
                          size: Size.infinite,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

class RectangleBrushHelper {
  late List<(double, double)> vertices;

  RectangleBrushHelper({
    required int cx,
    required int cy,
    required int px,
    required int py,
    required int radius,
  }) {
    final double vx = (cx - px).toDouble();
    final double vy = (cy - py).toDouble();

    final (nx, ny) = _getOrthogonalVector(vx, vy);

    final (double, double) p1 = (px + radius * nx, py + radius * ny);
    final (double, double) p2 = (px - radius * nx, py - radius * ny);
    final (double, double) p3 = (cx + radius * nx, cy + radius * ny);
    final (double, double) p4 = (cx - radius * nx, cy - radius * ny);

    vertices = _getVertices([p1, p2, p3, p4]);
  }

  (double, double) _getOrthogonalVector(double x, double y) {
    final double size = sqrt(x * x + y * y);
    return (-y / size, x / size);
  }

  List<(double, double)> _getVertices(List<(double, double)> points) {
    double sum(double a, double b) => a + b;
    final cx = points.map((p) => p.$1).reduce(sum) / 4.0;
    final cy = points.map((p) => p.$2).reduce(sum) / 4.0;

    double key((double, double) p) => atan2(p.$2 - cy, p.$1 - cx);

    points.sort((p1, p2) => key(p1).compareTo(key(p2)));

    return points;
  }

  (int, int, int, int) getBounds() {
    final xMin = vertices.map((p) => p.$1).reduce(min).toInt();
    final yMin = vertices.map((p) => p.$2).reduce(min).toInt();
    final xMax = vertices.map((p) => p.$1).reduce(max).toInt();
    final yMax = vertices.map((p) => p.$2).reduce(max).toInt();

    return (xMin, yMin, xMax, yMax);
  }

  bool isInside(int x, int y) {
    double px = x.toDouble();
    double py = y.toDouble();

    final eps = 1e-9;
    for (int i = 0; i < 4; ++i) {
      final (ax, ay) = vertices[i];
      final (bx, by) = vertices[(i + 1) % 4];

      final cross = (bx - ax) * (py - ay) - (by - ay) * (px - ax);

      if (cross < -eps) {
        return false;
      }
    }

    return true;
  }
}
