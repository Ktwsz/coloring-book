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

  late Uint32List _pixelBuffer;
  final List<List<(int, int, int, int)>> _undoStack = [];
  final List<List<(int, int, int, int)>> _redoStack = [];

  static const int _maxHistory = 15;

  ui.Image? _renderedImage;

  ui.Image? get renderedImage => _renderedImage;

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
      _pixelBuffer = Uint32List.fromList(
        contourMask.map((int byte) {
          int byteInverse = 255 - byte;
          return (byteInverse) |
              (byteInverse << 8) |
              (byteInverse << 16) |
              (255 << 24);
        }).toList(),
      );
    }
    _rebuildRasterImage();
    _buildUnderlightImage();
  }

  bool get canUndo => _undoStack.isNotEmpty;

  bool get canRedo => _redoStack.isNotEmpty;

  Uint32List get pixelBuffer => _pixelBuffer;

  double get completionProgress {
    int totalColorable = 0;
    int colored = 0;
    for (int i = 0; i < width * height; i++) {
      if (contourMask[i] != 255 &&
          palette[colorIndexMap[i]].toARGB32() != 0xFFFFFFFF) {
        totalColorable++;
        if (_pixelBuffer[i] != 0xFFFFFFFF) {
          colored++;
        }
      }
    }
    if (totalColorable == 0) return 1.0;
    return (colored / totalColorable).clamp(0.0, 1.0);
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

  void _saveUndoState(int x, int y, int prevColor, int newColor) {
    if (_undoStack.length >= _maxHistory) {
      _undoStack.removeAt(0);
    }
    _undoStack.last.add((x, y, prevColor, newColor));
  }

  void undo() {
    if (!canUndo) return;
    _redoStack.add(convertUndoAndRedo(_undoStack.last));

    applyChanges(_undoStack.removeLast());

    _rebuildRasterImage();
    notifyListeners();
  }

  List<(int, int, int, int)> convertUndoAndRedo(
    List<(int, int, int, int)> undoList,
  ) {
    return undoList.map((el) => (el.$1, el.$2, el.$4, el.$3)).toList();
  }

  void redo() {
    if (!canRedo) return;
    _undoStack.add(convertUndoAndRedo(_redoStack.last));

    applyChanges(_redoStack.removeLast());

    _rebuildRasterImage();
    notifyListeners();
  }

  void resetCanvas() {
    _redoStack.clear();
    _undoStack.add(List.empty(growable: true));

    makeEdgeColor(int byte) {
      int byteInverse = 255 - byte;
      return (byteInverse) |
          (byteInverse << 8) |
          (byteInverse << 16) |
          (255 << 24);
    }

    for (int y = 0; y < height; y++) {
      for (int x = 0; x < width; x++) {
        final idx = index(x, y);

        _saveUndoState(
          x,
          y,
          _pixelBuffer[idx],
          makeEdgeColor(contourMask[idx]),
        );
        _pixelBuffer[idx] = makeEdgeColor(contourMask[idx]);
      }
    }

    _rebuildRasterImage();
    notifyListeners();
  }

  void applyChanges(List<(int, int, int, int)> changes) {
    for (final (x, y, prevColor, _) in changes) {
      _pixelBuffer[index(x, y)] = prevColor;
    }
  }

  void onPointerDown(Offset localPos, bool isTap) {
    if (currentTool == CanvasTool.hand) return;
    if (currentTool == CanvasTool.bucket) {
      if (strictSpotMatching && palette.isNotEmpty) {
        final x = localPos.dx.toInt().clamp(0, width - 1);
        final y = localPos.dy.toInt().clamp(0, height - 1);
        final spotIdx = colorIndexMap[index(x, y)];

        if (spotIdx != currentColorIdx) {
          onIncorrectColorSpot?.call();
          return;
        }
      }
      _undoStack.add(List.empty(growable: true));
      _redoStack.clear();
      _applyBucket(localPos);
    } else if (currentTool == CanvasTool.brush) {
      if (strictSpotMatching &&
          palette.isNotEmpty &&
          currentTool == CanvasTool.brush) {
        final x = localPos.dx.toInt().clamp(0, width - 1);
        final y = localPos.dy.toInt().clamp(0, height - 1);
        final spotIdx = colorIndexMap[index(x, y)];

        if (spotIdx != currentColorIdx) {
          onIncorrectColorSpot?.call();
        }
      }
      _undoStack.add(List.empty(growable: true));
      _redoStack.clear();
      _applyBrush(localPos, isTap);
    } else {
      _undoStack.add(List.empty(growable: true));
      _redoStack.clear();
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
    if (_undoStack.last.isEmpty) {
      _undoStack.removeLast();
    }
    _rebuildRasterImage();
  }

  void _applyBucket(Offset pos) {
    final x = pos.dx.toInt().clamp(0, width - 1);
    final y = pos.dy.toInt().clamp(0, height - 1);

    if (strictSpotMatching && palette.isNotEmpty) {
      final spotIdx = colorIndexMap[index(x, y)];
      if (spotIdx != currentColorIdx) {
        onIncorrectColorSpot?.call();
        return;
      }
    }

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
      notifyListeners();
    }
  }

  void _applyBrush(Offset pos, bool isTap) {
    final cx = pos.dx.toInt();
    final cy = pos.dy.toInt();

    bool modified = false;
    if (previousBrushPos == null ||
        (cx - previousBrushPos!.dx.toInt()).abs() < strokeRadius.toInt() ||
        (cy - previousBrushPos!.dy.toInt()).abs() < strokeRadius.toInt()) {
      modified = _applyBrushPoint(cx, cy);
    } else {
      modified = _applyBrushPoint(cx, cy);
      modified = _applyBrushRectangle(cx, cy) || modified;
    }

    if (!isTap) {
      previousBrushPos = pos;
    }

    if (modified) {
      _rebuildRasterImage();
      notifyListeners();
    }
  }

  void _applyEraser(Offset pos, bool isTap) {
    final x = pos.dx.toInt();
    final y = pos.dy.toInt();

    bool modified = false;
    if (previousBrushPos == null ||
        (x - previousBrushPos!.dx.toInt()).abs() < strokeRadius.toInt() ||
        (y - previousBrushPos!.dy.toInt()).abs() < strokeRadius.toInt()) {
      modified = _applyEraserPoint(x, y);
    } else {
      modified = _applyEraserPoint(x, y);
      modified = _applyEraserRectangle(x, y) || modified;
    }

    if (!isTap) {
      previousBrushPos = pos;
    }

    if (modified) {
      _rebuildRasterImage();
      notifyListeners();
    }
  }

  bool _applyBrushRectangle(int cx, int cy) {
    final r = strokeRadius.toInt();

    final px = previousBrushPos!.dx.toInt();
    final py = previousBrushPos!.dy.toInt();

    final helper = RectangleBrushHelper(
      cx: cx,
      cy: cy,
      px: px,
      py: py,
      radius: r,
    );

    final (xMin, yMin, xMax, yMax) = helper.getBounds();

    bool modified = false;

    for (int x = xMin; x < xMax; ++x) {
      for (int y = yMin; y < yMax; ++y) {
        if (helper.isInside(x, y)) {
          modified = colorPixel(x, y) || modified;
        }
      }
    }

    return modified;
  }

  bool _applyBrushPoint(int cx, int cy) {
    final r = strokeRadius.toInt();
    bool modified = false;

    final rSquared = r * r;

    for (int dy = -r; dy <= r; dy++) {
      final py = cy + dy;
      if (py < 0 || py >= height) continue;

      for (int dx = -r; dx <= r; dx++) {
        final px = cx + dx;
        if (px < 0 || px >= width) continue;

        if (dx * dx + dy * dy <= rSquared) {
          modified = colorPixel(px, py) || modified;
        }
      }
    }

    return modified;
  }

  bool _applyEraserPoint(int cx, int cy) {
    final r = strokeRadius.toInt();
    bool modified = false;

    final rSquared = r * r;

    for (int dy = -r; dy <= r; dy++) {
      final py = cy + dy;
      if (py < 0 || py >= height) continue;

      for (int dx = -r; dx <= r; dx++) {
        final px = cx + dx;
        if (px < 0 || px >= width) continue;

        if (dx * dx + dy * dy <= rSquared) {
          modified = erasePixel(px, py) || modified;
        }
      }
    }

    return modified;
  }

  bool _applyEraserRectangle(int cx, int cy) {
    final r = strokeRadius.toInt();

    final px = previousBrushPos!.dx.toInt();
    final py = previousBrushPos!.dy.toInt();

    final helper = RectangleBrushHelper(
      cx: cx,
      cy: cy,
      px: px,
      py: py,
      radius: r,
    );

    final (xMin, yMin, xMax, yMax) = helper.getBounds();

    bool modified = false;

    for (int x = xMin; x < xMax; ++x) {
      for (int y = yMin; y < yMax; ++y) {
        if (helper.isInside(x, y)) {
          modified = erasePixel(x, y) || modified;
        }
      }
    }

    return modified;
  }

  void _rebuildRasterImage() {
    final Completer<ui.Image> completer = Completer();

    final byteData = Uint8List(width * height * 4);
    for (int i = 0; i < _pixelBuffer.length; i++) {
      final argb = _pixelBuffer[i];
      final a = (argb >> 24) & 0xFF;
      final r = (argb >> 16) & 0xFF;
      final g = (argb >> 8) & 0xFF;
      final b = argb & 0xFF;

      final outIdx = i * 4;
      byteData[outIdx] = r;
      byteData[outIdx + 1] = g;
      byteData[outIdx + 2] = b;
      byteData[outIdx + 3] = a;
    }

    ui.decodeImageFromPixels(byteData, width, height, ui.PixelFormat.rgba8888, (
      ui.Image img,
    ) {
      _renderedImage = img;
      notifyListeners();
      completer.complete(img);
    });
  }

  void _buildUnderlightImage() {
    if (palette.isEmpty) return;

    final byteData = Uint8List(width * height * 4);
    for (int i = 0; i < width * height; i++) {
      final spotIdx = colorIndexMap[i];
      final outIdx = i * 4;

      if (spotIdx < palette.length && contourMask[i] != 255) {
        final c = palette[spotIdx];
        byteData[outIdx] = c.red;
        byteData[outIdx + 1] = c.green;
        byteData[outIdx + 2] = c.blue;
        byteData[outIdx + 3] = 255;
      } else {
        byteData[outIdx] = 0;
        byteData[outIdx + 1] = 0;
        byteData[outIdx + 2] = 0;
        byteData[outIdx + 3] = 0;
      }
    }

    ui.decodeImageFromPixels(byteData, width, height, ui.PixelFormat.rgba8888, (
      ui.Image img,
    ) {
      _underlightImage = img;
      notifyListeners();
    });
  }

  bool colorPixel(int x, int y) {
    final idx = index(x, y);
    final paintColor = palette[currentColorIdx].toARGB32();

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

    if (contourMask[idx] == 255 || _pixelBuffer[idx] == 255) {
      return false;
    }

    final white = Color.fromARGB(255, 255, 255, 255).toARGB32();

    _saveUndoState(x, y, _pixelBuffer[idx], white);
    _pixelBuffer[idx] = white;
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
  final bool showUnderlight;
  final double underlightOpacity;
  final Uint8List contourMask;
  final int canvasWidth;
  final int canvasHeight;

  DoodlePainter({
    required this.paintLayer,
    this.underlightImage,
    this.showUnderlight = false,
    this.underlightOpacity = 0.35,
    required this.contourMask,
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

    // 1. Draw user's colored pixel layer underneath
    if (paintLayer != null) {
      canvas.drawImageRect(
        paintLayer!,
        srcRect,
        dstRect,
        Paint()..filterQuality = FilterQuality.none,
      );
    }

    // 2. Draw underlight hint layer if enabled
    if (showUnderlight && underlightImage != null) {
      final hintPaint = Paint()
        ..filterQuality = FilterQuality.none
        ..color = Color.fromRGBO(255, 255, 255, underlightOpacity);
      canvas.drawImageRect(underlightImage!, srcRect, dstRect, hintPaint);
    }

    // 2. Draw contour mask on top (ink lines are always sharp and preserved)
    final paint = Paint()
      ..color = Colors.black
      ..style = PaintingStyle.fill;

    final scaleX = size.width / canvasWidth;
    final scaleY = size.height / canvasHeight;

    for (int y = 0; y < canvasHeight; y++) {
      for (int x = 0; x < canvasWidth; x++) {
        if (contourMask[y * canvasWidth + x] == 255) {
          canvas.drawRect(
            Rect.fromLTWH(x * scaleX, y * scaleY, scaleX, scaleY),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant DoodlePainter oldDelegate) => true;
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

  Offset _toCanvasCoordinates(Offset globalPosition, BuildContext context) {
    final renderBox = context.findRenderObject() as RenderBox;
    final localPos = renderBox.globalToLocal(globalPosition);
    final matrix = _transformController.value;
    final inverted = Matrix4.inverted(matrix);
    final transformed = MatrixUtils.transformPoint(inverted, localPos);

    // Map to intrinsic canvas coordinates
    final scaleX = widget.controller.width / renderBox.size.width;
    final scaleY = widget.controller.height / renderBox.size.height;
    return Offset(transformed.dx * scaleX, transformed.dy * scaleY);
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
              child: IgnorePointer(
                ignoring: isHand,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (details) => widget.controller.onPointerDown(
                    _toCanvasCoordinates(details.globalPosition, context),
                    true,
                  ),
                  onPanStart: (details) => widget.controller.onPointerDown(
                    _toCanvasCoordinates(details.globalPosition, context),
                    false,
                  ),
                  onPanUpdate: (details) => widget.controller.onPointerMove(
                    _toCanvasCoordinates(details.globalPosition, context),
                  ),
                  onPanEnd: (_) => widget.controller.onPointerUp(),
                  child: CustomPaint(
                    painter: DoodlePainter(
                      paintLayer: widget.controller.renderedImage,
                      underlightImage: widget.controller.underlightImage,
                      showUnderlight: widget.controller.showUnderlight,
                      underlightOpacity: widget.controller.underlightOpacity,
                      contourMask: widget.controller.contourMask,
                      canvasWidth: widget.controller.width,
                      canvasHeight: widget.controller.height,
                    ),
                    size: Size.infinite,
                  ),
                ),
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
