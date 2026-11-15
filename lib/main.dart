import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_svg/svg.dart';
import 'package:image_picker/image_picker.dart';

import 'coloring_canvas.dart';
import 'cv_processor.dart';
import 'painting_collection.dart';

void main() {
  runApp(const MainApp());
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

  @override
  void initState() {
    super.initState();
    PaintingCollectionManager.instance.init();
  }

  @override
  void dispose() {
    _autoSaveTimer?.cancel();
    _controller?.removeListener(_onCanvasChanged);
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _pickAndProcessImage(ImageSource source) async {
    try {
      final picker = ImagePicker();
      final pickedFile = await picker.pickImage(source: source);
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
          paletteCount: 6,
        ),
      );

      _controller?.removeListener(_onCanvasChanged);
      _controller?.dispose();
      _activeProject = null;
      final controller = ColoringCanvasController(
        width: result.width,
        height: result.height,
        contourMask: result.contourMask,
        colorIndexMap: result.colorIndexMap,
        palette: result.suggestedPalette,
        strictSpotMatching: _strictSpotMatching,
        showUnderlight: _showUnderlight,
        onIncorrectColorSpot: () {
          if (!mounted) return;
          ScaffoldMessenger.of(context).clearSnackBars();
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Color mismatch! Put this color in its original spot.',
              ),
              duration: Duration(milliseconds: 1200),
              behavior: SnackBarBehavior.floating,
            ),
          );
        },
      );

      controller.addListener(_onCanvasChanged);

      setState(() {
        _controller = controller;
        _palette = result.suggestedPalette;
        if (_palette.isNotEmpty) {
          controller.currentColorIdx = 0;
        }
        _isLoading = false;
      });

      if (mounted) {
        await _promptSaveToCollection();
      }
    } catch (e) {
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
    _controller?.removeListener(_onCanvasChanged);
    _controller?.dispose();
    final controller = ColoringCanvasController(
      width: project.width,
      height: project.height,
      contourMask: project.contourMask,
      colorIndexMap: project.colorIndexMap,
      palette: project.palette,
      initialPixelBuffer: project.pixelBuffer,
      strictSpotMatching: _strictSpotMatching,
      showUnderlight: _showUnderlight,
      onIncorrectColorSpot: () {
        if (!mounted) return;
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Color mismatch! Put this color in its original spot.',
            ),
            duration: Duration(milliseconds: 1200),
            behavior: SnackBarBehavior.floating,
          ),
        );
      },
    );

    controller.addListener(_onCanvasChanged);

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
    _autoSaveTimer = Timer(const Duration(milliseconds: 700), () {
      _performAutoSave();
    });
  }

  Future<void> _performAutoSave() async {
    final project = _activeProject;
    final controller = _controller;
    if (project == null || controller == null || !mounted) return;

    final progress = controller.completionProgress;
    final isFinished = project.isFinished || (progress >= 0.99);

    final saved = await PaintingCollectionManager.instance.saveProject(
      id: project.id,
      title: project.title,
      width: controller.width,
      height: controller.height,
      contourMask: controller.contourMask,
      colorIndexMap: controller.colorIndexMap,
      palette: _palette,
      pixelBuffer: controller.pixelBuffer,
      thumbnailPng: controller.generateCompositePng(),
      isFinished: isFinished,
      progress: progress,
    );

    if (mounted) {
      _activeProject = saved;
    }
  }

  Future<void> _promptSaveToCollection() async {
    if (_controller == null || !mounted) return;

    final defaultTitle =
        'Doodle #${PaintingCollectionManager.instance.projects.length + 1}';
    final nameController = TextEditingController(text: defaultTitle);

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

    if (shouldSave == true && mounted && _controller != null) {
      final title = nameController.text.trim().isEmpty
          ? defaultTitle
          : nameController.text.trim();

      final saved = await PaintingCollectionManager.instance.saveProject(
        id: null,
        title: title,
        width: _controller!.width,
        height: _controller!.height,
        contourMask: _controller!.contourMask,
        colorIndexMap: _controller!.colorIndexMap,
        palette: _palette,
        pixelBuffer: _controller!.pixelBuffer,
        thumbnailPng: _controller!.generateCompositePng(),
        isFinished: _controller!.completionProgress >= 0.99,
        progress: _controller!.completionProgress,
      );

      if (mounted) {
        setState(() => _activeProject = saved);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Saved "$title" to collection. Changes are saved automatically.',
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _activeProject == null ? 'DoodleColor' : _activeProject!.title,
        ),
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
          if (_controller != null)
            ListenableBuilder(
              listenable: _controller!,
              builder: (context, _) => Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.undo),
                    tooltip: 'Undo',
                    onPressed: _controller!.canUndo ? _controller!.undo : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.redo),
                    tooltip: 'Redo',
                    onPressed: _controller!.canRedo ? _controller!.redo : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh),
                    tooltip: 'Reset doodle',
                    onPressed: _controller!.resetCanvas,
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

    if (_controller == null) {
      return const SizedBox.shrink();
    }

    return Stack(
      children: [
        Positioned.fill(
          child: Container(
            color: Colors.grey.shade200,
            child: InteractiveColoringCanvas(controller: _controller!),
          ),
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 16,
          child: SafeArea(child: _buildFloatingToolbox()),
        ),
      ],
    );
  }

  Widget _buildFloatingToolbox() {
    return ListenableBuilder(
      listenable: _controller!,
      builder: (context, _) {
        final tool = _controller!.currentTool;
        final showColors =
            tool == CanvasTool.brush || tool == CanvasTool.bucket;
        final showSizeSlider =
            tool == CanvasTool.brush || tool == CanvasTool.eraser;

        return Card(
          elevation: 8,
          shadowColor: Colors.black38,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          color: Theme.of(context).colorScheme.surface.withOpacity(0.95),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (showColors) ...[
                  _buildPaletteSelector(),
                  const Divider(height: 12),
                ],
                if (showSizeSlider) ...[
                  _buildStrokeSizeSlider(),
                  const Divider(height: 12),
                ],
                _buildToolButtons(),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildStrokeSizeSlider() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: Row(
        children: [
          const Icon(Icons.circle, size: 8, color: Colors.grey),
          Expanded(
            child: Slider(
              value: _controller!.strokeRadius.clamp(2.0, 40.0),
              min: 2.0,
              max: 40.0,
              divisions: 19,
              label: '${_controller!.strokeRadius.toInt()} px',
              onChanged: (val) {
                setState(() {
                  _controller!.strokeRadius = val;
                });
              },
            ),
          ),
          const Icon(Icons.circle, size: 22, color: Colors.grey),
        ],
      ),
    );
  }

  Widget _buildPaletteSelector() {
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: _palette.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final isSelected = _controller!.currentColorIdx == index;

          return GestureDetector(
            onTap: () {
              setState(() {
                _controller!.currentColorIdx = index;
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

  Widget _buildToolButtons() {
    final activeColor = Theme.of(context).colorScheme.primary;
    final inactiveColor = Colors.grey.shade600;

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        IconButton(
          icon: const Icon(Icons.brush),
          tooltip: 'Brush',
          color: _controller!.currentTool == CanvasTool.brush
              ? activeColor
              : inactiveColor,
          onPressed: () {
            setState(() => _controller!.currentTool = CanvasTool.brush);
          },
        ),
        IconButton(
          icon: const Icon(Icons.format_color_fill),
          tooltip: 'Bucket',
          color: _controller!.currentTool == CanvasTool.bucket
              ? activeColor
              : inactiveColor,
          onPressed: () {
            setState(() => _controller!.currentTool = CanvasTool.bucket);
          },
        ),
        IconButton(
          icon: SvgPicture.asset(
            'assets/icons/ink_eraser.svg',
            width: 24,
            height: 24,
            colorFilter: ColorFilter.mode(
              _controller!.currentTool == CanvasTool.eraser
                  ? activeColor
                  : inactiveColor,
              BlendMode.srcIn,
            ),
          ),
          tooltip: 'Eraser',
          onPressed: () {
            setState(() => _controller!.currentTool = CanvasTool.eraser);
          },
        ),
        IconButton(
          icon: const Icon(Icons.back_hand),
          tooltip: 'Hand',
          color: _controller!.currentTool == CanvasTool.hand
              ? activeColor
              : inactiveColor,
          onPressed: () {
            setState(() => _controller!.currentTool = CanvasTool.hand);
          },
        ),
      ],
    );
  }
}
