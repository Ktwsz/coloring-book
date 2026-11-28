import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/svg.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';

import 'coloring_canvas.dart';
import 'cv_processor.dart';
import 'painting_collection.dart';

void main() {
  runApp(const MainApp());
}

class _ThumbnailJob {
  final int width;
  final int height;
  final Uint32List pixels;
  final Uint8List contourMask;

  const _ThumbnailJob(this.width, this.height, this.pixels, this.contourMask);
}

Uint8List _encodeThumbnail(_ThumbnailJob job) {
  final pixels = job.pixels;
  final mask = job.contourMask;
  for (int i = 0; i < pixels.length; i++) {
    if (mask[i] == 255) pixels[i] = 0xFF000000;
  }

  final image = img.Image.fromBytes(
    width: job.width,
    height: job.height,
    bytes: pixels.buffer,
    numChannels: 4,
    order: img.ChannelOrder.bgra,
  );

  return img.encodePng(image);
}

Future<Uint8List> _generateThumbnailAsync(ColoringCanvasController c) {
  return compute(
    _encodeThumbnail,
    _ThumbnailJob(
      c.width,
      c.height,
      Uint32List.fromList(c.pixelBuffer),
      c.contourMask,
    ),
  );
}

class MainApp extends StatelessWidget {
  const MainApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'DoodleColor',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF5C6BC0)),
        useMaterial3: true,
      ),
      home: const DoodleColoringScreen(),
    );
  }
}

class DoodleColoringScreen extends StatefulWidget {
  const DoodleColoringScreen({super.key});

  @override
  State<DoodleColoringScreen> createState() => _DoodleColoringScreenState();
}

class _DoodleColoringScreenState extends State<DoodleColoringScreen> {
  ColoringCanvasController? _controller;
  PaintingProject? _activeProject;
  List<Color> _palette = [];
  bool _isLoading = false;
  String? _errorMessage;
  bool _strictSpotMatching = true;
  bool _showUnderlight = false;
  Timer? _autoSaveTimer;
  bool _isSaving = false;
  bool _saveQueued = false;

  @override
  void initState() {
    super.initState();
    PaintingCollectionManager.instance.init();
  }

  @override
  void dispose() {
    _autoSaveTimer?.cancel();
    _disposeController();
    super.dispose();
  }

  void _disposeController() {
    _controller?.removeListener(_onCanvasChanged);
    _controller?.dispose();
    _controller = null;
  }

  void _onIncorrectColorSpot() {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(
      const SnackBar(
        content: Text('Color mismatch! Put this color in its original spot.'),
        duration: Duration(milliseconds: 1200),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  ColoringCanvasController _createController({
    required int width,
    required int height,
    required Uint8List contourMask,
    required Uint8List colorIndexMap,
    required List<Color> palette,
    Uint32List? initialPixelBuffer,
  }) {
    final controller = ColoringCanvasController(
      width: width,
      height: height,
      contourMask: contourMask,
      colorIndexMap: colorIndexMap,
      palette: palette,
      initialPixelBuffer: initialPixelBuffer,
      strictSpotMatching: _strictSpotMatching,
      showUnderlight: _showUnderlight,
      onIncorrectColorSpot: _onIncorrectColorSpot,
    );
    controller.addListener(_onCanvasChanged);
    return controller;
  }

  Future<void> _pickAndProcessImage(ImageSource source) async {
    try {
      final pickedFile = await ImagePicker().pickImage(source: source);
      if (pickedFile == null) return;

      final bytes = await pickedFile.readAsBytes();
      await _processDoodleBytes(bytes);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Failed to load image: $e')));
    }
  }

  void _showImportSourceSheet() {
    showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library),
              title: const Text('Choose from Gallery'),
              onTap: () {
                Navigator.of(context).pop();
                _pickAndProcessImage(ImageSource.gallery);
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera),
              title: const Text('Take a Photo'),
              onTap: () {
                Navigator.of(context).pop();
                _pickAndProcessImage(ImageSource.camera);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _processDoodleBytes(Uint8List bytes) async {
    _autoSaveTimer?.cancel();
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final result = await CvProcessor.processDoodle(
        bytes,
        options: const CvOptions(
          maxDimension: 800,
          adaptiveWindowSize: 15,
          adaptiveConstant: 8,
        ),
      );
      if (!mounted) return;

      _disposeController();
      final controller = _createController(
        width: result.width,
        height: result.height,
        contourMask: result.contourMask,
        colorIndexMap: result.colorIndexMap,
        palette: result.suggestedPalette,
      );

      setState(() {
        _controller = controller;
        _palette = result.suggestedPalette;
        if (_palette.isNotEmpty) {
          controller.currentColorIdx = 0;
        }
        _isLoading = false;
      });

      await _promptSaveToCollection();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = e.toString();
        _isLoading = false;
      });
    }
  }

  Future<void> _openCollectionGallery() async {
    if (_autoSaveTimer?.isActive ?? false) {
      _autoSaveTimer?.cancel();
      await _performAutoSave();
    }
    if (!mounted) return;

    final selected = await Navigator.of(context).push<PaintingProject>(
      MaterialPageRoute(builder: (_) => const PaintingGalleryScreen()),
    );

    if (selected != null) {
      _loadProject(selected);
    } else if (_activeProject != null) {
      final updated = PaintingCollectionManager.instance.projects
          .where((p) => p.id == _activeProject!.id)
          .firstOrNull;

      if (updated != null && updated.title != _activeProject!.title) {
        setState(() {
          _activeProject = updated;
        });
      }
    }
  }

  void _loadProject(PaintingProject project) {
    _autoSaveTimer?.cancel();
    _disposeController();
    final controller = _createController(
      width: project.width,
      height: project.height,
      contourMask: project.contourMask,
      colorIndexMap: project.colorIndexMap,
      palette: project.palette,
      initialPixelBuffer: project.pixelBuffer,
    );

    setState(() {
      _activeProject = project;
      _controller = controller;
      _palette = project.palette;
      if (_palette.isNotEmpty) {
        controller.currentColorIdx = 0;
      }
    });
  }

  void _onCanvasChanged() {
    if (_activeProject != null) {
      _scheduleAutoSave();
    }
  }

  void _scheduleAutoSave() {
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 700), _performAutoSave);
  }

  Future<void> _performAutoSave() async {
    if (_isSaving) {
      _saveQueued = true;
      return;
    }
    final project = _activeProject;
    final controller = _controller;
    if (project == null || controller == null || !mounted) return;

    _isSaving = true;
    try {
      final pixelSnapshot = Uint32List.fromList(controller.pixelBuffer);
      final thumbnail = await _generateThumbnailAsync(controller);
      if (!mounted || !identical(controller, _controller)) return;

      final saved = await PaintingCollectionManager.instance.saveProject(
        id: project.id,
        title: project.title,
        width: controller.width,
        height: controller.height,
        contourMask: controller.contourMask,
        colorIndexMap: controller.colorIndexMap,
        palette: _palette,
        pixelBuffer: pixelSnapshot,
        thumbnailPng: thumbnail,
        isFinished: project.isFinished,
      );

      if (mounted && _activeProject?.id == saved.id) {
        _activeProject = saved;
      }
    } finally {
      _isSaving = false;
      if (_saveQueued) {
        _saveQueued = false;
        _scheduleAutoSave();
      }
    }
  }

  Future<void> _promptSaveToCollection() async {
    if (_controller == null || !mounted) return;

    final defaultTitle =
        'Doodle #${PaintingCollectionManager.instance.projects.length + 1}';
    final nameController = TextEditingController(text: defaultTitle);

    try {
      final shouldSave = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogCtx) => AlertDialog(
          title: const Text('Save to Collection'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Enter a title to add this painting to your collection:',
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nameController,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Painting Title'),
              ),
            ],
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('Save'),
            ),
          ],
        ),
      );

      final controller = _controller;
      if (shouldSave != true || !mounted || controller == null) return;

      final trimmed = nameController.text.trim();
      final title = trimmed.isEmpty ? defaultTitle : trimmed;

      final pixelSnapshot = Uint32List.fromList(controller.pixelBuffer);
      final thumbnail = await _generateThumbnailAsync(controller);
      if (!mounted || !identical(controller, _controller)) return;

      final saved = await PaintingCollectionManager.instance.saveProject(
        id: null,
        title: title,
        width: controller.width,
        height: controller.height,
        contourMask: controller.contourMask,
        colorIndexMap: controller.colorIndexMap,
        palette: _palette,
        pixelBuffer: pixelSnapshot,
        thumbnailPng: thumbnail,
        isFinished: false,
      );

      if (!mounted) return;

      setState(() => _activeProject = saved);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Saved "$title" to collection. Changes are saved automatically.',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    } finally {
      nameController.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Scaffold(
      appBar: AppBar(
        title: Text(_activeProject?.title ?? 'DoodleColor'),
        actions: [
          IconButton(
            icon: const Icon(Icons.collections_bookmark_outlined),
            tooltip: 'My Collection',
            onPressed: _openCollectionGallery,
          ),
          IconButton(
            icon: Icon(_strictSpotMatching ? Icons.lock : Icons.lock_open),
            tooltip: _strictSpotMatching
                ? 'Strict Spot Matching: ON'
                : 'Free Color Mode: OFF',
            onPressed: () {
              setState(() {
                _strictSpotMatching = !_strictSpotMatching;
                _controller?.strictSpotMatching = _strictSpotMatching;
              });
            },
          ),
          IconButton(
            icon: Icon(
              _showUnderlight ? Icons.lightbulb : Icons.lightbulb_outline,
            ),
            tooltip: _showUnderlight
                ? 'Underlight Colors: ON'
                : 'Underlight Colors: OFF',
            onPressed: () {
              setState(() {
                _showUnderlight = !_showUnderlight;
                _controller?.showUnderlight = _showUnderlight;
              });
            },
          ),
          IconButton(
            icon: const Icon(Icons.add_photo_alternate),
            tooltip: 'Import image',
            onPressed: _isLoading ? null : _showImportSourceSheet,
          ),
          if (controller != null)
            ListenableBuilder(
              listenable: _controller!,
              builder: (context, _) => Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.undo),
                    tooltip: 'Undo',
                    onPressed: controller.canUndo ? controller.undo : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.redo),
                    tooltip: 'Redo',
                    onPressed: controller.canRedo ? controller.redo : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh),
                    tooltip: 'Reset doodle',
                    onPressed: controller.resetCanvas,
                  ),
                ],
              ),
            ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('Extracting contours & palette with CV...'),
          ],
        ),
      );
    }

    if (_errorMessage != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Error: $_errorMessage',
                style: const TextStyle(color: Colors.red),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: _showImportSourceSheet,
                icon: const Icon(Icons.add_photo_alternate),
                label: const Text('Import Image'),
              ),
            ],
          ),
        ),
      );
    }

    final controller = _controller;
    if (controller == null) {
      return const SizedBox.shrink();
    }

    return Stack(
      children: [
        Positioned.fill(
          child: ColoredBox(
            color: Colors.grey.shade200,
            child: InteractiveColoringCanvas(controller: controller),
          ),
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 16,
          child: SafeArea(child: _buildFloatingToolbox(controller)),
        ),
      ],
    );
  }

  Widget _buildFloatingToolbox(ColoringCanvasController controller) {
    final tool = controller.currentTool;
    final showColors = tool == CanvasTool.brush || tool == CanvasTool.bucket;
    final showSizeSlider =
        tool == CanvasTool.brush || tool == CanvasTool.eraser;

    return Card(
      elevation: 8,
      shadowColor: Colors.black38,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.95),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showColors) ...[
              _buildPaletteSelector(controller),
              const Divider(height: 12),
            ],
            if (showSizeSlider) ...[
              _buildStrokeSizeSlider(controller),
              const Divider(height: 12),
            ],
            _buildToolButtons(controller),
          ],
        ),
      ),
    );
  }

  Widget _buildStrokeSizeSlider(ColoringCanvasController controller) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: Row(
        children: [
          const Icon(Icons.circle, size: 8, color: Colors.grey),
          Expanded(
            child: Slider(
              value: controller.strokeRadius.clamp(2.0, 40.0),
              min: 2.0,
              max: 40.0,
              divisions: 19,
              label: '${controller.strokeRadius.toInt()} px',
              onChanged: (val) {
                setState(() {
                  controller.strokeRadius = val;
                });
              },
            ),
          ),
          const Icon(Icons.circle, size: 22, color: Colors.grey),
        ],
      ),
    );
  }

  Widget _buildPaletteSelector(ColoringCanvasController controller) {
    return SizedBox(
      height: 48,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        scrollDirection: Axis.horizontal,
        itemCount: _palette.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final isSelected = controller.currentColorIdx == index;

          return GestureDetector(
            onTap: () {
              setState(() {
                controller.currentColorIdx = index;
              });
            },
            child: Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: _palette[index],
                shape: BoxShape.circle,
                border: Border.all(
                  color: isSelected ? Colors.black87 : Colors.black26,
                  width: isSelected ? 3 : 1,
                ),
              ),
              child: isSelected
                  ? const Icon(Icons.check, size: 18, color: Colors.white)
                  : null,
            ),
          );
        },
      ),
    );
  }

  Widget _buildToolButtons(ColoringCanvasController controller) {
    final activeColor = Theme.of(context).colorScheme.primary;
    final inactiveColor = Colors.grey.shade600;
    final current = controller.currentTool;

    Color colorFor(CanvasTool t) => current == t ? activeColor : inactiveColor;
    void select(CanvasTool t) => setState(() => controller.currentTool = t);

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        IconButton(
          icon: const Icon(Icons.brush),
          tooltip: 'Brush',
          color: colorFor(CanvasTool.brush),
          onPressed: () => select(CanvasTool.brush),
        ),
        IconButton(
          icon: const Icon(Icons.format_color_fill),
          tooltip: 'Bucket',
          color: colorFor(CanvasTool.bucket),
          onPressed: () => select(CanvasTool.bucket),
        ),
        IconButton(
          icon: SvgPicture.asset(
            'assets/icons/ink_eraser.svg',
            width: 24,
            height: 24,
            colorFilter: ColorFilter.mode(
              colorFor(CanvasTool.eraser),
              BlendMode.srcIn,
            ),
          ),
          tooltip: 'Eraser',
          onPressed: () => select(CanvasTool.eraser),
        ),
        IconButton(
          icon: const Icon(Icons.back_hand),
          tooltip: 'Hand',
          color: colorFor(CanvasTool.hand),
          onPressed: () => select(CanvasTool.hand),
        ),
      ],
    );
  }
}
