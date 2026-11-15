import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

/// Data model representing a saved painting project (started or finished).
class PaintingProject {
  final String id;
  String title;
  final DateTime createdAt;
  DateTime updatedAt;
  bool isFinished;
  final int width;
  final int height;
  final Uint8List contourMask;
  final Uint8List colorIndexMap;
  final List<Color> palette;
  Uint32List pixelBuffer;
  Uint8List thumbnailPng;

  PaintingProject({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.isFinished,
    required this.width,
    required this.height,
    required this.contourMask,
    required this.colorIndexMap,
    required this.palette,
    required this.pixelBuffer,
    required this.thumbnailPng,
  });
}

/// Repository managing local storage and lifecycle of painting projects.
class PaintingCollectionManager extends ChangeNotifier {
  static final PaintingCollectionManager instance =
      PaintingCollectionManager._();

  PaintingCollectionManager._();

  final List<PaintingProject> _projects = [];

  List<PaintingProject> get projects => List.unmodifiable(_projects);
  bool _isInitialized = false;

  Directory? _getStorageDir() {
    try {
      final dir = Directory(
        '${Directory.systemTemp.path}/doodle_paintings_store',
      );
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      return dir;
    } catch (_) {
      return null;
    }
  }

  Future<void> init() async {
    if (_isInitialized) return;
    _isInitialized = true;

    final dir = _getStorageDir();
    if (dir == null) return;

    try {
      final metaFiles = dir.listSync().where(
        (f) => f.path.endsWith('.meta.json'),
      );
      for (final metaEntity in metaFiles) {
        if (metaEntity is! File) continue;
        try {
          final jsonStr = await metaEntity.readAsString();
          final Map<String, dynamic> json = jsonDecode(jsonStr);
          final id = json['id'] as String;

          final maskFile = File('${dir.path}/$id.mask.bin');
          final pixelsFile = File('${dir.path}/$id.pixels.bin');
          final thumbFile = File('${dir.path}/$id.thumb.png');
          final colorMapFile = File('${dir.path}/$id.colormap.bin');

          if (!maskFile.existsSync() ||
              !pixelsFile.existsSync() ||
              !thumbFile.existsSync()) {
            continue;
          }

          final contourMask = await maskFile.readAsBytes();
          final pixelBytes = await pixelsFile.readAsBytes();
          final thumbnailPng = await thumbFile.readAsBytes();
          final colorIndexMap = await colorMapFile.readAsBytes();

          final pixelBuffer = pixelBytes.buffer.asUint32List(
            pixelBytes.offsetInBytes,
            pixelBytes.lengthInBytes ~/ 4,
          );

          final palette = (json['palette'] as List<dynamic>)
              .map((c) => Color(c as int))
              .toList();

          _projects.add(
            PaintingProject(
              id: id,
              title: json['title'] as String,
              createdAt: DateTime.parse(json['createdAt'] as String),
              updatedAt: DateTime.parse(json['updatedAt'] as String),
              isFinished: json['isFinished'] as bool? ?? false,
              width: json['width'] as int,
              height: json['height'] as int,
              contourMask: contourMask,
              colorIndexMap: colorIndexMap,
              palette: palette,
              pixelBuffer: Uint32List.fromList(pixelBuffer),
              thumbnailPng: thumbnailPng,
            ),
          );
        } catch (_) {
          // Skip damaged entries
        }
      }
      _projects.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      notifyListeners();
    } catch (_) {}
  }

  Future<PaintingProject> saveProject({
    String? id,
    required String title,
    required int width,
    required int height,
    required Uint8List contourMask,
    required Uint8List colorIndexMap,
    required List<Color> palette,
    required Uint32List pixelBuffer,
    required Uint8List thumbnailPng,
    required bool isFinished,
  }) async {
    final now = DateTime.now();
    final projectId = id ?? 'doodle_${now.millisecondsSinceEpoch}';
    final existingIndex = _projects.indexWhere((p) => p.id == projectId);
    final createdAt = existingIndex >= 0
        ? _projects[existingIndex].createdAt
        : now;

    final project = PaintingProject(
      id: projectId,
      title: title,
      createdAt: createdAt,
      updatedAt: now,
      isFinished: isFinished,
      width: width,
      height: height,
      contourMask: contourMask,
      colorIndexMap: colorIndexMap,
      palette: palette,
      pixelBuffer: Uint32List.fromList(pixelBuffer),
      thumbnailPng: thumbnailPng,
    );

    if (existingIndex >= 0) {
      _projects[existingIndex] = project;
    } else {
      _projects.insert(0, project);
    }

    final dir = _getStorageDir();
    if (dir != null) {
      try {
        final meta = {
          'id': projectId,
          'title': title,
          'createdAt': createdAt.toIso8601String(),
          'updatedAt': now.toIso8601String(),
          'isFinished': isFinished,
          'width': width,
          'height': height,
          'palette': palette.map((c) => c.toARGB32()).toList(),
        };
        await File('${dir.path}/$projectId.meta.json')
            .writeAsString(jsonEncode(meta));
        await File('${dir.path}/$projectId.mask.bin').writeAsBytes(contourMask);
        await File('${dir.path}/$projectId.pixels.bin')
            .writeAsBytes(pixelBuffer.buffer.asUint8List());
        await File('${dir.path}/$projectId.thumb.png')
            .writeAsBytes(thumbnailPng);
        await File('${dir.path}/$projectId.colormap.bin')
            .writeAsBytes(colorIndexMap);
      } catch (_) {}
    }

    notifyListeners();
    return project;
  }

  Future<void> deleteProject(String id) async {
    _projects.removeWhere((p) => p.id == id);
    final dir = _getStorageDir();
    if (dir != null) {
      try {
        for (final suffix in [
          '.meta.json',
          '.mask.bin',
          '.pixels.bin',
          '.thumb.png',
          '.colormap.bin',
        ]) {
          final f = File('${dir.path}/$id$suffix');
          if (f.existsSync()) f.deleteSync();
        }
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> renameProject(String id, String newTitle) async {
    final trimmed = newTitle.trim();
    if (trimmed.isEmpty) return;

    final index = _projects.indexWhere((p) => p.id == id);
    if (index == -1) return;

    final project = _projects[index];
    await saveProject(
      id: project.id,
      title: trimmed,
      width: project.width,
      height: project.height,
      contourMask: project.contourMask,
      colorIndexMap: project.colorIndexMap,
      palette: project.palette,
      pixelBuffer: project.pixelBuffer,
      thumbnailPng: project.thumbnailPng,
      isFinished: project.isFinished,
    );
  }

  Future<void> toggleFinished(PaintingProject project) async {
    project.isFinished = !project.isFinished;
    project.updatedAt = DateTime.now();
    await saveProject(
      id: project.id,
      title: project.title,
      width: project.width,
      height: project.height,
      contourMask: project.contourMask,
      colorIndexMap: project.colorIndexMap,
      palette: project.palette,
      pixelBuffer: project.pixelBuffer,
      thumbnailPng: project.thumbnailPng,
      isFinished: project.isFinished,
    );
  }
}

/// Screen displaying saved paintings organized by In-Progress and Finished states.
class PaintingGalleryScreen extends StatefulWidget {
  const PaintingGalleryScreen({super.key});

  @override
  State<PaintingGalleryScreen> createState() => _PaintingGalleryScreenState();
}

class _PaintingGalleryScreenState extends State<PaintingGalleryScreen> {
  int _filterIndex = 0; // 0: All, 1: In Progress, 2: Finished

  Future<void> _showRenameDialog(PaintingProject project) async {
    final textController = TextEditingController(text: project.title);

    final newTitle = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('Rename Painting'),
        content: TextField(
          controller: textController,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Painting Title',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (val) => Navigator.of(dialogCtx).pop(val),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(textController.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );

    if (newTitle != null &&
        newTitle.trim().isNotEmpty &&
        newTitle.trim() != project.title) {
      await PaintingCollectionManager.instance.renameProject(
        project.id,
        newTitle,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = PaintingCollectionManager.instance;

    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        final all = manager.projects;
        final inProgress = all.where((p) => !p.isFinished).toList();
        final finished = all.where((p) => p.isFinished).toList();

        final filteredList = switch (_filterIndex) {
          1 => inProgress,
          2 => finished,
          _ => all,
        };

        return Scaffold(
          appBar: AppBar(title: const Text('My Paintings Collection')),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16.0,
                  vertical: 8.0,
                ),
                child: SegmentedButton<int>(
                  segments: [
                    ButtonSegment(value: 0, label: Text('All (${all.length})')),
                    ButtonSegment(
                      value: 1,
                      label: Text('In Progress (${inProgress.length})'),
                    ),
                    ButtonSegment(
                      value: 2,
                      label: Text('Finished (${finished.length})'),
                    ),
                  ],
                  selected: {_filterIndex},
                  onSelectionChanged: (selected) {
                    setState(() => _filterIndex = selected.first);
                  },
                ),
              ),
              Expanded(
                child: filteredList.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.brush_outlined,
                              size: 64,
                              color: Colors.grey.shade400,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              'No paintings here yet.',
                              style: TextStyle(
                                color: Colors.grey.shade600,
                                fontSize: 16,
                              ),
                            ),
                          ],
                        ),
                      )
                    : GridView.builder(
                        padding: const EdgeInsets.all(12),
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 2,
                              childAspectRatio: 0.72,
                              crossAxisSpacing: 12,
                              mainAxisSpacing: 12,
                            ),
                        itemCount: filteredList.length,
                        itemBuilder: (context, index) {
                          final project = filteredList[index];
                          return _buildProjectCard(project);
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildProjectCard(PaintingProject project) {
    return Card(
      elevation: 2,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: InkWell(
        onTap: () => Navigator.of(context).pop(project),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Container(
                color: Colors.grey.shade100,
                child: Image.memory(project.thumbnailPng, fit: BoxFit.contain),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          project.title,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      PopupMenuButton<String>(
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.more_vert, size: 20),
                        onSelected: (val) {
                          if (val == 'rename') {
                            _showRenameDialog(project);
                          } else if (val == 'delete') {
                            PaintingCollectionManager.instance.deleteProject(
                              project.id,
                            );
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'rename', child: Text('Rename')),
                          PopupMenuItem(
                            value: 'delete',
                            child: Text(
                              'Delete',
                              style: TextStyle(color: Colors.red),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Row(
                          children: project.isFinished
                              ? [
                                  Icon(
                                    Icons.check_circle,
                                    size: 14,
                                    color: Colors.green,
                                  ),
                                  const SizedBox(width: 4),
                                  Expanded(
                                    child: Text(
                                      project.isFinished
                                          ? 'Finished'
                                          : 'Finish: ',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: project.isFinished
                                            ? Colors.green
                                            : Colors.grey.shade600,
                                        fontWeight: FontWeight.w600,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ]
                              : [
                                  Expanded(
                                    child: Text(
                                      project.isFinished
                                          ? 'Finished'
                                          : 'Finish: ',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: project.isFinished
                                            ? Colors.green
                                            : Colors.grey.shade600,
                                        fontWeight: FontWeight.w600,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                        ),
                      ),
                      Transform.scale(
                        scale: 0.75,
                        child: Switch(
                          value: project.isFinished,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          onChanged: (_) {
                            PaintingCollectionManager.instance.toggleFinished(
                              project,
                            );
                          },
                        ),
                      ),
                    ],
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
