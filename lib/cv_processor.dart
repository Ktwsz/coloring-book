import 'dart:core';
import 'dart:math' as math;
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

  final int minPaletteCount;
  final int maxPaletteCount;

  final int sampleCount;

  final double elbowThreshold;

  final double mergeDistance;

  const CvOptions({
    this.maxDimension = 1536,
    this.adaptiveWindowSize = 15,
    this.adaptiveConstant = 8,
    this.minPaletteCount = 2,
    this.maxPaletteCount = 12,
    this.sampleCount = 20000,
    this.elbowThreshold = 0.5,
    this.mergeDistance = 30.0,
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
        final int newHeight = (decoded.height / ratio).round();

        decoded = cv.resize(decoded, (
          options.maxDimension,
          newHeight,
        ), interpolation: cv.INTER_NEAREST);
      } else {
        final double ratio = decoded.height / options.maxDimension;
        final int newWidth = (decoded.width / ratio).round();

        decoded = cv.resize(decoded, (
          newWidth,
          options.maxDimension,
        ), interpolation: cv.INTER_NEAREST);
      }
    }

    final (palette, colorIndexMap) = _extractPalette(decoded, options);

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

  static (List<Color>, Uint8List) _extractPalette(
    cv.Mat image,
    CvOptions options,
  ) {
    final Uint8List bgr = image.data;
    final int pixelCount = image.width * image.height;

    final rnd = math.Random();
    final int n = math.min(options.sampleCount, pixelCount);
    final samples = List<double>.filled(n * 3, 0);
    for (int i = 0; i < n; i++) {
      final int p = (n == pixelCount ? i : rnd.nextInt(pixelCount)) * 3;
      samples[i * 3] = bgr[p].toDouble();
      samples[i * 3 + 1] = bgr[p + 1].toDouble();
      samples[i * 3 + 2] = bgr[p + 2].toDouble();
    }

    final sampleMat = cv.Mat.fromList(n, 3, cv.MatType.CV_32FC1, samples);

    List<List<double>> bestCenters = const [];
    double? prevCompactness;

    for (int k = options.minPaletteCount; k <= options.maxPaletteCount; k++) {
      if (k > n) break;
      final (double compactness, cv.Mat _, cv.Mat centers) = cv.kmeans(
        sampleMat,
        k,
        cv.Mat.empty(),
        (cv.TERM_EPS + cv.TERM_MAX_ITER, 50, 1.0),
        3,
        cv.KMEANS_PP_CENTERS,
      );

      final current = _centersToList(centers);

      if (prevCompactness != null && prevCompactness > 0) {
        final gain = (prevCompactness - compactness) / prevCompactness;
        if (gain < options.elbowThreshold) break;
      }
      bestCenters = current;
      prevCompactness = compactness;
    }

    final merged = _mergeCenters(bestCenters, options.mergeDistance);

    final labels = Uint8List(pixelCount);

    for (int i = 0; i < pixelCount; i++) {
      final int p = i * 3;
      final b = bgr[p], g = bgr[p + 1], r = bgr[p + 2];
      int best = 0;
      double bestD = double.infinity;
      for (int c = 0; c < merged.length; c++) {
        final m = merged[c];
        final db = b - m[0], dg = g - m[1], dr = r - m[2];
        final d = db * db + dg * dg + dr * dr;
        if (d < bestD) {
          bestD = d;
          best = c;
        }
      }
      labels[i] = best;
    }

    final colors = merged
        .map(
          (c) => Color.fromARGB(
            255,
            c[2].round().clamp(0, 255),
            c[1].round().clamp(0, 255),
            c[0].round().clamp(0, 255),
          ),
        )
        .toList();

    return (colors, labels);
  }

  static List<List<double>> _centersToList(cv.Mat centers) => [
    for (int i = 0; i < centers.rows; i++)
      [
        centers.atF32(i, i1: 0),
        centers.atF32(i, i1: 1),
        centers.atF32(i, i1: 2),
      ],
  ];

  static List<List<double>> _mergeCenters(
    List<List<double>> centers,
    double threshold,
  ) {
    final t2 = threshold * threshold;
    final result = <List<double>>[];
    final counts = <int>[];

    for (final c in centers) {
      int target = -1;
      for (int i = 0; i < result.length; i++) {
        final r = result[i];
        final d =
            (c[0] - r[0]) * (c[0] - r[0]) +
            (c[1] - r[1]) * (c[1] - r[1]) +
            (c[2] - r[2]) * (c[2] - r[2]);
        if (d < t2) {
          target = i;
          break;
        }
      }
      if (target == -1) {
        result.add([...c]);
        counts.add(1);
      } else {
        final n = counts[target];
        for (int j = 0; j < 3; j++) {
          result[target][j] = (result[target][j] * n + c[j]) / (n + 1);
        }
        counts[target] = n + 1;
      }
    }
    return result;
  }
}
