import 'dart:collection';
import 'dart:typed_data';

class ScanlineFloodFill {
  static bool fill({
    required Uint8List colorIndexMap,
    required Uint8List contourMask,
    required int width,
    required int height,
    required int startX,
    required int startY,
    required int fillIdx,
    required bool Function(int x, int y) colorPixel,
  }) {
    if (startX < 0 || startX >= width || startY < 0 || startY >= height) {
      return false;
    }

    final startIndex = startY * width + startX;

    if (contourMask[startIndex] == 255 ||
        colorIndexMap[startIndex] != fillIdx) {
      return false;
    }

    final visited = <int>{};

    final queue = Queue<(int, int)>();
    queue.add((startX, startY));
    while (queue.isNotEmpty) {
      final (x, y) = queue.removeFirst();

      for (int dx = -1; dx <= 1; ++dx) {
        for (int dy = -1; dy <= 1; ++dy) {
          if (dx == 0 && dy == 0) {
            continue;
          }

          int nx = x + dx;
          int ny = y + dy;
          if (nx < 0 || nx >= width || ny < 0 || ny >= height) {
            continue;
          }

          final idx = ny * width + nx;

          if (contourMask[idx] == 255 ||
              colorIndexMap[idx] != fillIdx ||
              visited.contains(idx)) {
            continue;
          }

          visited.add(idx);
          colorPixel(nx, ny);

          queue.add((nx, ny));
        }
      }
    }

    return true;
  }
}
