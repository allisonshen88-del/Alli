import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

late List<CameraDescription> _cameras;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _cameras = await availableCameras();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: FigmaScanPage(),
    );
  }
}

class ScanReport {
  final bool itemDetected;
  final String itemName;
  final bool recyclable;
  final String sortingStatus;
  final double? score;
  final String? modelName;
  final String? errorMessage;

  const ScanReport({
    required this.itemDetected,
    this.itemName = 'Please scan again',
    this.recyclable = false,
    this.sortingStatus = '',
    this.score,
    this.modelName,
    this.errorMessage,
  });

  const ScanReport.notDetected()
      : itemDetected = false,
        itemName = 'Please scan again',
        recyclable = false,
        sortingStatus = '',
        score = null,
        modelName = null,
        errorMessage = null;

  const ScanReport.failed(this.errorMessage)
      : itemDetected = false,
        itemName = 'Please scan again',
        recyclable = false,
        sortingStatus = '',
        score = null,
        modelName = null;
}

class ScanHistoryEntry {
  final Uint8List photoBytes;
  final String itemName;

  const ScanHistoryEntry({
    required this.photoBytes,
    required this.itemName,
  });
}

class FigmaScanPage extends StatefulWidget {
  const FigmaScanPage({super.key});

  @override
  State<FigmaScanPage> createState() => _FigmaScanPageState();
}

class _FigmaScanPageState extends State<FigmaScanPage> {
  CameraController? _controller;
  bool _isInitializingCamera = false;
  bool _isScanning = false;
  bool _cameraUnavailable = false;
  Uint8List? _capturedBytes;
  ScanReport? _report;
  final List<ScanHistoryEntry> _scanHistory = [];

  static const Color _sheetDark = Color(0xFF1A2525);
  static const Color _cardLight = Color(0xFFECEFED);
  static const Color _cyanBracket = Color(0xFF53E2D2);
  static const Color _mintBadge = Color(0xFF7BE8B4);
  static const Color _mintText = Color(0xFF145338);

  // Backend started via: .\.venv\Scripts\python.exe scripts/serve_images.py
  // Check /docs/frontend-contract.md if the route path differs from /predict.
  static String get _apiBaseUrl {
    const configuredUrl = String.fromEnvironment('TRASHVISION_API_BASE_URL');
    if (configuredUrl.isNotEmpty) return configuredUrl;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      return 'http://10.0.2.2:8000';
    }
    return 'http://127.0.0.1:8000';
  }
  static String get _scanEndpoint =>
      '${_apiBaseUrl.replaceAll(RegExp(r'/+$'), '')}/predict';
  static const String _multipartFieldName = 'file';
  static const double _minConfidenceScore = 0.25;

  static const Set<String> _recyclableLabels = {
    'cardboard',
    'glass',
    'metal',
    'paper',
    'plastic',
  };

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  Future<void> _initCamera({bool forceReinit = false}) async {
    if (_isInitializingCamera) return;
    if (!forceReinit && _controller != null && _controller!.value.isInitialized) {
      return;
    }

    _isInitializingCamera = true;
    try {
      if (_cameras.isEmpty) {
        _cameras = await availableCameras();
      }
      if (_cameras.isEmpty) {
        if (mounted) {
          setState(() {
            _cameraUnavailable = true;
          });
        }
        return;
      }

      final previous = _controller;
      _controller = null;
      if (previous != null) {
        if (mounted) {
          setState(() {});
        }
        await previous.dispose();
      }

      final controller = CameraController(
        _cameras.first,
        ResolutionPreset.high,
        enableAudio: false,
      );
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _controller = controller;
        _cameraUnavailable = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _cameraUnavailable = true;
        });
      }
    } finally {
      _isInitializingCamera = false;
    }
  }

  String _formatLabel(String rawLabel) {
    final cleaned = rawLabel.trim().replaceAll('_', ' ');
    if (cleaned.isEmpty) return 'Please scan again';
    return cleaned[0].toUpperCase() + cleaned.substring(1);
  }

  Future<ScanReport> _runItemScan(XFile photo, Uint8List bytes) async {
    try {
      final uri = Uri.parse(_scanEndpoint);
      final request = http.MultipartRequest('POST', uri)
        ..files.add(
          http.MultipartFile.fromBytes(
            _multipartFieldName,
            bytes,
            filename: photo.name.isEmpty ? 'capture.jpg' : photo.name,
          ),
        );

      final streamedResponse = await request.send().timeout(
        const Duration(seconds: 30),
      );
      final response = await http.Response.fromStream(streamedResponse);

      if (response.statusCode < 200 || response.statusCode >= 300) {
        Map<String, dynamic>? payload;
        try {
          payload = jsonDecode(response.body) as Map<String, dynamic>?;
        } catch (_) {
          payload = null;
        }
        final detail = payload?['detail'];
        final errorMessage = detail is String
            ? detail
            : detail is List
                ? 'Request validation failed'
                : 'Classification failed (HTTP ${response.statusCode})';
        return ScanReport.failed(errorMessage);
      }

      final Map<String, dynamic> data =
          jsonDecode(response.body) as Map<String, dynamic>;

      final String rawLabel = (data['label'] as String? ?? '').trim().toLowerCase();
      final double score = (data['score'] as num?)?.toDouble() ?? 0.0;
      final String? modelName = data['model'] as String?;

      if (rawLabel.isEmpty || score < _minConfidenceScore) {
        return const ScanReport.notDetected();
      }

      final bool isRecyclable = _recyclableLabels.contains(rawLabel);
      final String confidenceText = '${(score * 100).toStringAsFixed(1)}%';

      return ScanReport(
        itemDetected: true,
        itemName: _formatLabel(rawLabel),
        recyclable: isRecyclable,
        sortingStatus: 'Sorting... ($confidenceText)',
        score: score,
        modelName: modelName,
      );
    } on TimeoutException {
      return const ScanReport.failed(
        'The request timed out. Make sure the backend is running.',
      );
    } on http.ClientException catch (error) {
      return ScanReport.failed(
        'Could not connect to the backend: ${error.message}',
      );
    } catch (error) {
      return ScanReport.failed('Could not classify the image: $error');
    }
  }

  Future<void> _onScanPressed() async {
    final controller = _controller;
    if (_isScanning || controller == null || !controller.value.isInitialized) {
      return;
    }

    setState(() {
      _isScanning = true;
    });

    try {
      final XFile shot = await controller.takePicture();
      final Uint8List bytes = await shot.readAsBytes();
      final resultFuture = _runItemScan(shot, bytes);
      await _initCamera(forceReinit: true);
      final ScanReport result = await resultFuture;

      if (!mounted) return;
      setState(() {
        _capturedBytes = bytes;
        _report = result;
        _scanHistory.insert(
          0,
          ScanHistoryEntry(
            photoBytes: bytes,
            itemName:
                result.itemDetected ? result.itemName : 'Unidentified item',
          ),
        );
      });
    } finally {
      if (mounted) {
        setState(() {
          _isScanning = false;
        });
      }
    }
  }

  Future<void> _resetToCamera() async {
    setState(() {
      _capturedBytes = null;
      _report = null;
      _isScanning = false;
    });
    await _initCamera(forceReinit: true);
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final bool showReport = _report != null;

    if (_cameraUnavailable && !showReport) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: Text(
            'No camera was found on this device.',
            style: TextStyle(color: Colors.white),
          ),
        ),
      );
    }

    if (!showReport && (controller == null || !controller.value.isInitialized)) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(child: CircularProgressIndicator(color: _cyanBracket)),
      );
    }

    final double cameraAspectRatio =
        controller != null && controller.value.isInitialized
            ? (controller.value.previewSize != null
                ? controller.value.previewSize!.width /
                    controller.value.previewSize!.height
                : controller.value.aspectRatio)
            : 16 / 9;

    return Scaffold(
      backgroundColor: showReport ? _sheetDark : Colors.black,
      drawer: _buildHistoryDrawer(),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final bool isWide = constraints.maxWidth > 600;

          if (showReport) {
            return _buildReportView(constraints, isWide, _report!);
          }
          return _buildLiveScanView(
            constraints,
            isWide,
            controller!,
            cameraAspectRatio,
          );
        },
      ),
    );
  }

  Widget _buildHistoryDrawer() {
    return Drawer(
      backgroundColor: _sheetDark,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Scan History',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${_scanHistory.length} ${_scanHistory.length == 1 ? 'scan' : 'scans'}',
                    style: const TextStyle(color: Colors.white60),
                  ),
                ],
              ),
            ),
            const Divider(color: Colors.white24, height: 1),
            Expanded(
              child: _scanHistory.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'Your scanned items will appear here.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white60),
                        ),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: _scanHistory.length,
                      separatorBuilder: (context, index) =>
                          const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final entry = _scanHistory[index];
                        return Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.memory(
                                  entry.photoBytes,
                                  width: 56,
                                  height: 56,
                                  fit: BoxFit.cover,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  entry.itemName,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              IconButton(
                                onPressed: () {
                                  setState(() {
                                    _scanHistory.removeAt(index);
                                  });
                                },
                                icon: const Icon(Icons.delete_outline_rounded),
                                color: Colors.white70,
                                tooltip: 'Delete scan',
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLiveScanView(
    BoxConstraints constraints,
    bool isWide,
    CameraController controller,
    double cameraAspectRatio,
  ) {
    final double frameWidth =
        isWide ? constraints.maxWidth * 0.88 : constraints.maxWidth * 0.80;
    final double frameHeight =
        isWide ? constraints.maxHeight * 0.76 : constraints.maxHeight * 0.56;

    return Stack(
      alignment: Alignment.center,
      children: [
        Positioned(
          top: 16,
          right: 16,
          child: Builder(
            builder: (context) => IconButton.filledTonal(
              onPressed: Scaffold.of(context).openDrawer,
              icon: const Icon(Icons.history_rounded),
              style: IconButton.styleFrom(
                backgroundColor: Colors.white,
                foregroundColor: _sheetDark,
              ),
              tooltip: 'Scan history',
            ),
          ),
        ),
        Center(
          child: SizedBox(
            width: constraints.maxWidth,
            height: constraints.maxHeight,
            child: ClipRect(
              child: FittedBox(
                fit: BoxFit.cover,
                alignment: Alignment.center,
                child: SizedBox(
                  width: constraints.maxWidth,
                  height: constraints.maxWidth / cameraAspectRatio,
                  child: CameraPreview(controller),
                ),
              ),
            ),
          ),
        ),
        Center(
          child: SizedBox(
            width: frameWidth,
            height: frameHeight,
            child: CustomPaint(
              painter: _CornerBracketsPainter(
                color: _cyanBracket,
                strokeWidth: 4,
                cornerLength: 34,
                radius: 24,
              ),
            ),
          ),
        ),
        Positioned(
          bottom: 24,
          left: 20,
          right: 20,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                decoration: BoxDecoration(
                  color: _sheetDark.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: const BoxDecoration(
                                  color: _cyanBracket,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                _isScanning ? 'Scanning :D ...' : 'Ready to scan',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 15,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          const Text(
                            'Hold your camera steady',
                            style: TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 10),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: LinearProgressIndicator(
                              minHeight: 4,
                              value: _isScanning ? null : 0.65,
                              backgroundColor: Colors.white12,
                              valueColor: const AlwaysStoppedAnimation<Color>(
                                _cyanBracket,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 14),
                    FilledButton.icon(
                      onPressed: _isScanning ? null : _onScanPressed,
                      style: FilledButton.styleFrom(
                        backgroundColor: _cyanBracket,
                        foregroundColor: _sheetDark,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                      icon: _isScanning
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: _sheetDark,
                              ),
                            )
                          : const Icon(Icons.camera_alt_rounded),
                      label: Text(_isScanning ? 'Wait' : 'Scan'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildReportView(
    BoxConstraints constraints,
    bool isWide,
    ScanReport report,
  ) {
    final double photoHeight =
        isWide ? constraints.maxHeight * 0.42 : constraints.maxHeight * 0.44;
    final controller = _controller;
    final double cameraAspectRatio =
        controller != null && controller.value.isInitialized
            ? (controller.value.previewSize != null
                ? controller.value.previewSize!.width /
                    controller.value.previewSize!.height
                : controller.value.aspectRatio)
            : 16 / 9;

    return Column(
      children: [
        SizedBox(
          width: double.infinity,
          height: photoHeight,
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (controller != null && controller.value.isInitialized)
                FittedBox(
                  fit: BoxFit.cover,
                  child: SizedBox(
                    width: constraints.maxWidth,
                    height: constraints.maxWidth / cameraAspectRatio,
                    child: CameraPreview(controller),
                  ),
                )
              else if (_capturedBytes != null)
                Image.memory(_capturedBytes!, fit: BoxFit.cover),
              Positioned(
                top: 16,
                left: 16,
                child: IconButton.filledTonal(
                  onPressed: _resetToCamera,
                  icon: const Icon(Icons.arrow_back_rounded),
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: _sheetDark,
                  ),
                  tooltip: 'Scan again',
                ),
              ),
              Positioned(
                top: 16,
                right: 16,
                child: Builder(
                  builder: (context) => IconButton.filledTonal(
                    onPressed: Scaffold.of(context).openDrawer,
                    icon: const Icon(Icons.history_rounded),
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: _sheetDark,
                    ),
                    tooltip: 'Scan history',
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: Transform.translate(
            offset: const Offset(0, -24),
            child: Container(
              width: double.infinity,
              padding: EdgeInsets.symmetric(
                horizontal: isWide ? constraints.maxWidth * 0.14 : 24,
                vertical: 28,
              ),
              decoration: const BoxDecoration(
                color: _sheetDark,
                borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
              ),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Report after scan',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'thank you for scanning here is the report',
                      style: TextStyle(
                        color: Colors.white60,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 22),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        color: _cardLight,
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: report.itemDetected
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'ITEM DETECTED',
                                  style: TextStyle(
                                    color: Colors.black54,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.1,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  report.itemName,
                                  style: const TextStyle(
                                    color: Colors.black87,
                                    fontSize: 26,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const SizedBox(height: 16),
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    const Text(
                                      'Recyclable',
                                      style: TextStyle(
                                        color: Colors.black87,
                                        fontSize: 16,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 6,
                                      ),
                                      decoration: BoxDecoration(
                                        color: report.recyclable
                                            ? _mintBadge
                                            : Colors.black12,
                                        borderRadius:
                                            BorderRadius.circular(999),
                                      ),
                                      child: Text(
                                        report.recyclable ? 'Yes' : 'No',
                                        style: TextStyle(
                                          color: report.recyclable
                                              ? _mintText
                                              : Colors.black87,
                                          fontWeight: FontWeight.w700,
                                          fontSize: 14,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  report.sortingStatus,
                                  style: const TextStyle(
                                    color: Colors.black54,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ],
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'NO ITEM DETECTED',
                                  style: TextStyle(
                                    color: Colors.black54,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.1,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  report.errorMessage ?? 'Please scan again',
                                  style: const TextStyle(
                                    color: Colors.black87,
                                    fontSize: 24,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                    ),
                    const SizedBox(height: 20),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: _resetToCamera,
                        style: FilledButton.styleFrom(
                          backgroundColor: _cyanBracket,
                          foregroundColor: _sheetDark,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        child: const Text(
                          'Scan Another Item',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _CornerBracketsPainter extends CustomPainter {
  final Color color;
  final double strokeWidth;
  final double cornerLength;
  final double radius;

  const _CornerBracketsPainter({
    required this.color,
    required this.strokeWidth,
    required this.cornerLength,
    required this.radius,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    final double w = size.width;
    final double h = size.height;
    final double r = radius;
    final double len = cornerLength;

    canvas.drawPath(
      Path()
        ..moveTo(0, r + len)
        ..lineTo(0, r)
        ..quadraticBezierTo(0, 0, r, 0)
        ..lineTo(r + len, 0),
      paint,
    );

    canvas.drawPath(
      Path()
        ..moveTo(w - r - len, 0)
        ..lineTo(w - r, 0)
        ..quadraticBezierTo(w, 0, w, r)
        ..lineTo(w, r + len),
      paint,
    );

    canvas.drawPath(
      Path()
        ..moveTo(0, h - r - len)
        ..lineTo(0, h - r)
        ..quadraticBezierTo(0, h, r, h)
        ..lineTo(r + len, h),
      paint,
    );

    canvas.drawPath(
      Path()
        ..moveTo(w - r - len, h)
        ..lineTo(w - r, h)
        ..quadraticBezierTo(w, h, w, h - r)
        ..lineTo(w, h - r - len),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _CornerBracketsPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.cornerLength != cornerLength ||
        oldDelegate.radius != radius;
  }
}