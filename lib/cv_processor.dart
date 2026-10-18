import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:dartcv4/dartcv.dart' as cv;

class DoodleProcessingResult {
  final int width;
  final int height;

  /// 1-bit or 8-bit alpha mask where 255 indicates an edge/contour and 0 indicates paper/interior.
  final Uint8List contourMask;

  /// Suggested dominant colors extracted from the sketch (excluding paper & dark contours).
  final List<Color> suggestedPalette;

  /// Pixel map containing the original matching palette index for each pixel.
  final Uint8List colorIndexMap;

  DoodleProcessingResult({
    required this.width,
    required this.height,
    required this.contourMask,
    required this.suggestedPalette,
    required this.colorIndexMap,
  });
}

class CvOptions {
  final int maxDimension;
  final int adaptiveWindowSize;
  final int adaptiveConstant;
  final int paletteCount;

  const CvOptions({
    this.maxDimension = 1536,
    this.adaptiveWindowSize = 15,
    this.adaptiveConstant = 8,
    this.paletteCount = 6,
  });
}

class CvProcessor {
  static Future<DoodleProcessingResult> processDoodle(
    Uint8List rawBytes, {
    CvOptions options = const CvOptions(),
  }) async {
    cv.Mat decoded = cv.imdecode(rawBytes, cv.IMREAD_COLOR);

    if (decoded.width > options.maxDimension ||
        decoded.height > options.maxDimension) {
      if (decoded.width >= decoded.height) {
        final double ratio = decoded.width / options.maxDimension;
        final int newHeight = (decoded.height * ratio).round();

        decoded = cv.resize(decoded, (
          options.maxDimension,
          newHeight,
        ), interpolation: cv.INTER_NEAREST);
      } else {
        final double ratio = decoded.height / options.maxDimension;
        final int newWidth = (decoded.width * ratio).round();

        decoded = cv.resize(decoded, (
          newWidth,
          options.maxDimension,
        ), interpolation: cv.INTER_NEAREST);
      }
    }

    final (palette, colorIndexMap) = _extractPalette(decoded, options.paletteCount); // locked coloring doesnt work...

    final cv.Mat grayscale = cv.cvtColor(decoded, cv.COLOR_BGR2GRAY);

    final cv.Mat smoothed = cv.blur(grayscale, (3, 3));

    final cv.Mat edges = cv.adaptiveThreshold(
      smoothed,
      255,
      cv.ADAPTIVE_THRESH_GAUSSIAN_C,
      cv.THRESH_BINARY_INV,
      options.adaptiveWindowSize,
      options.adaptiveConstant.toDouble(),
    );

    final cv.Mat closedMask = cv.morphologyEx(
      edges,
      cv.MORPH_CLOSE,
      cv.getStructuringElement(cv.MORPH_RECT, (3, 3)),
    );

    return DoodleProcessingResult(
      width: decoded.width,
      height: decoded.height,
      contourMask: Uint8List.fromList(closedMask.data),
      suggestedPalette: palette,
      colorIndexMap: Uint8List.fromList(colorIndexMap),
    );
  }

  static (List<Color>, Uint8List) _extractPalette(cv.Mat image, int targetCount) {

    final cv.Mat flattened = image.reshape(1, image.width * image.height);
    final cv.Mat converted = flattened.convertTo(cv.MatType.CV_32FC(1));

    final (double rval, cv.Mat bestLabels, cv.Mat centers) = cv.kmeans(
      converted,
      targetCount,
      cv.Mat.empty(),
      (cv.TERM_EPS + cv.TERM_MAX_ITER, 100, 1.0),
      10,
      cv.KMEANS_RANDOM_CENTERS,
    );

    final colors = <Color>[];

    for (int ix = 0; ix < centers.height; ix++) {
      final r = centers.atF32(ix, i1: 2);
      final g = centers.atF32(ix, i1: 1);
      final b = centers.atF32(ix, i1: 0);
      colors.add(Color.fromARGB(255, r.toInt(), g.toInt(), b.toInt()));
    }

    return (colors, bestLabels.convertTo(cv.MatType.CV_8UC(1)).data);
  }
}
