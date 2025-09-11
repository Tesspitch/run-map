import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart'; // TargetPlatform
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_tts/flutter_tts.dart';

void main() => runApp(const Map01());

class Map01 extends StatelessWidget {
  const Map01({super.key});
  @override
  Widget build(BuildContext context) =>
      const MaterialApp(debugShowCheckedModeBanner: false, home: AppMap());
}

enum WorkoutType { run, ride }

class _Sample {
  final LatLng pt;
  final DateTime t;
  _Sample(this.pt, this.t);
}

class AppMap extends StatefulWidget {
  const AppMap({super.key});
  @override
  State<AppMap> createState() => _AppMapState();
}

class _AppMapState extends State<AppMap> {
  late GoogleMapController mapController;
  final LatLng _fallbackCenter = const LatLng(13.7563, 100.5018);

  Future<LatLng>? _initialCameraFuture;

  // Map state
  final Set<Marker> _markers = {};
  Set<Polyline> _polylines = {};
  final MarkerId _runnerId = const MarkerId('runner');
  final MarkerId _startId = const MarkerId('start');
  DateTime _lastCameraMoveAt = DateTime.fromMillisecondsSinceEpoch(0);

  // Config
  final bool _drawRealtime = false;      // ไม่วาดเส้นขณะวิ่ง (เก็บจุดไว้)
  final bool _backgroundEnabled = true;  // ติดตามต่อเมื่อปิดจอ

  // Mode
  WorkoutType _mode = WorkoutType.run;
  bool get _isRun => _mode == WorkoutType.run;

  // States
  bool _gpsReady = false;
  bool _isRunning = false;
  bool _isPaused = false;
  bool _autoFollow = true;

  // Timer
  Timer? _timer;
  int _elapsedSec = 0;
  DateTime? _startTime;

  // Tracking data
  StreamSubscription<Position>? _posSub;
  final List<LatLng> _track = [];
  double _totalMeters = 0.0;
  double _maxSpeedMs = 0.0;

  // Current speed (window)
  final int _windowSec = 8;
  final List<_Sample> _samples = [];
  double _currentSpeedMs = 0.0;

  double get _currentSpeedKmh => _currentSpeedMs * 3.6;
  String get _currentPaceStr => _formatPaceFromSpeedMs(_currentSpeedMs);

  // Splits + voice
  double _nextSplitKm = 1.0;
  int _elapsedAtLastSplit = 0;
  final FlutterTts _tts = FlutterTts();

  // Split banner
  bool _splitVisible = false;
  String _splitTitle = '';
  String _splitSubtitle = '';
  Timer? _splitHideTimer;

  // Watchdog (แก้สตรีมเงียบ)
  Timer? _gpsWatch;
  DateTime _lastFixAt = DateTime.fromMillisecondsSinceEpoch(0);

  // History
  List<RunRecord> _history = [];

  @override
  void initState() {
    super.initState();
    _initTts();
    _initialCameraFuture = _getInitialTarget();
  }

  Future<void> _initTts() async {
    try {
      await _tts.setLanguage('th-TH');
      await _tts.setSpeechRate(0.48);
      await _tts.setVolume(1.0);
    } catch (_) {}
  }

  Future<void> _speak(String text) async {
    try {
      await _tts.stop();
      await _tts.speak(text);
    } catch (_) {}
  }

  void _showSplitToast(String title, String detail) {
    _splitHideTimer?.cancel();
    setState(() {
      _splitTitle = title;
      _splitSubtitle = detail;
      _splitVisible = true;
    });
    _splitHideTimer = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => _splitVisible = false);
    });
  }

  Future<LatLng> _getInitialTarget() async {
    final ok = await _ensureLocationReady();
    if (ok) {
      try {
        final p = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.best,
        );
        return LatLng(p.latitude, p.longitude);
      } catch (_) {}
    }
    return _fallbackCenter;
  }

  void _onMapCreated(GoogleMapController controller) {
    mapController = controller;
    _loadHistory();
  }

  Future<bool> _ensureLocationReady() async {
    final serviceOn = await Geolocator.isLocationServiceEnabled();
    if (!serviceOn) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('กรุณาเปิด Location Service')));
      }
      return false;
    }
    LocationPermission perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('แอปต้องการสิทธิ์เข้าถึงตำแหน่ง')));
      }
      return false;
    }
    setState(() => _gpsReady = true);
    return true;
  }

  Future<void> _primeFirstFix() async {
    try {
      final p = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.best,
      );
      if (_isRunning && !_isPaused) _onPosition(p);
    } catch (_) {}
  }

  void _startGpsWatchdog() {
    _gpsWatch?.cancel();
    _gpsWatch = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!_isRunning || _isPaused) return;
      // ถ้า 3 วินาทีไม่มีตำแหน่งใหม่ ให้ดึงมาเอง
      if (DateTime.now().difference(_lastFixAt).inSeconds >= 3) {
        try {
          final p = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.best,
          );
          if (_isRunning && !_isPaused) _onPosition(p);
        } catch (_) {}
      }
    });
  }

  void _startRun() async {
    final ok = await _ensureLocationReady();
    if (!ok) return;

    _isRunning = true;
    _isPaused = false;
    _autoFollow = true;

    // reset stats
    _elapsedSec = 0;
    _startTime = DateTime.now();
    _totalMeters = 0.0;
    _maxSpeedMs = 0.0;
    _track.clear();
    _samples.clear();
    _currentSpeedMs = 0.0;
    _nextSplitKm = 1.0;
    _elapsedAtLastSplit = 0;
    _lastFixAt = DateTime.fromMillisecondsSinceEpoch(0);

    _markers.clear();
    _polylines = {};

    // timer
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_isRunning && !_isPaused) setState(() => _elapsedSec++);
    });

    // subscribe location
    LocationSettings locSettings;
    if (defaultTargetPlatform == TargetPlatform.android) {
      locSettings = AndroidSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
        intervalDuration: const Duration(milliseconds: 500),
        forceLocationManager: false,
        foregroundNotificationConfig: _backgroundEnabled
            ? const ForegroundNotificationConfig(
                notificationTitle: 'กำลังติดตามการออกกำลังกาย',
                notificationText: 'กำลังติดตามตำแหน่งในพื้นหลัง',
                enableWakeLock: true,
                setOngoing: true,
              )
            : null,
      );
    } else if (defaultTargetPlatform == TargetPlatform.iOS) {
      locSettings = AppleSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
        activityType: ActivityType.fitness,
        pauseLocationUpdatesAutomatically: false,
        allowBackgroundLocationUpdates: _backgroundEnabled,
        showBackgroundLocationIndicator: _backgroundEnabled,
      );
    } else {
      locSettings = const LocationSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
      );
    }

    _posSub?.cancel();
    _posSub =
        Geolocator.getPositionStream(locationSettings: locSettings).listen(_onPosition);

    // Fallback: ปักหมุดจุดแรกทันที + watchdog กันสตรีมเงียบ
    await _primeFirstFix();
    _startGpsWatchdog();

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(_isRun ? 'เริ่มติดตามการวิ่ง' : 'เริ่มติดตามการปั่นจักรยาน')));
    }
  }

  void _pauseRun() {
    if (!_isRunning || _isPaused) return;
    _isPaused = true;
    _posSub?.pause();
    setState(() {});
  }

  void _resumeRun() {
    if (!_isRunning || !_isPaused) return;
    _isPaused = false;
    _posSub?.resume();
    setState(() {});
  }

  void _stopRun() async {
    if (!_isRunning) return;
    _isRunning = false;
    _isPaused = false;

    _timer?.cancel();
    _gpsWatch?.cancel();
    await _posSub?.cancel();

    final savedPath = _buildSavedPath(_track, minGapMeters: 8, maxPoints: 2000);

    final rec = RunRecord(
      type: _isRun ? 'run' : 'ride',
      start: _startTime ?? DateTime.now(),
      durationSec: _elapsedSec,
      distanceMeters: _totalMeters,
      maxSpeedMs: _maxSpeedMs,
      path: savedPath,
    );
    await _saveRecord(rec);

    // clear map
    setState(() {
      _polylines = {};
      _markers.removeWhere(
          (m) => m.markerId == _runnerId || m.markerId == _startId);
      _elapsedSec = 0;
      _totalMeters = 0.0;
      _maxSpeedMs = 0.0;
      _currentSpeedMs = 0.0;
      _samples.clear();
      _nextSplitKm = 1.0;
      _elapsedAtLastSplit = 0;
      _autoFollow = false;
      _splitVisible = false;
    });

    if (mounted) _openRecordDetail(rec);

    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('บันทึกผลการติดตามแล้ว')));
    }
  }

  // ===== onPosition แบบบวกระยะแน่ ๆ =====
  void _onPosition(Position p) {
    if (!_isRunning || _isPaused) return;

    _lastFixAt = DateTime.now();
    final pt = LatLng(p.latitude, p.longitude);

    // จุดแรก
    if (_track.isEmpty) {
      _track.add(pt);
      _markers.add(Marker(
        markerId: _startId,
        position: pt,
        infoWindow: const InfoWindow(title: 'เริ่มต้น'),
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueGreen),
      ));
      _markers.add(Marker(
        markerId: _runnerId,
        position: pt,
        infoWindow: const InfoWindow(title: 'ตำแหน่งปัจจุบัน'),
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueAzure),
      ));
      mapController.moveCamera(
        CameraUpdate.newCameraPosition(CameraPosition(target: pt, zoom: 16)),
      );
      setState(() {});
      return;
    }

    // ระยะจากจุดก่อนหน้า
    final prev = _track.last;
    final d = Geolocator.distanceBetween(
      prev.latitude, prev.longitude, pt.latitude, pt.longitude,
    );

    if (d < 0.5) {
      // noise เล็กมาก
    } else if (d <= 100.0) {
      _totalMeters += d;   // บวกระยะปกติ
      _track.add(pt);      // เก็บจุด
    } else {
      // กระโดดผิดปกติ: เก็บจุดไว้แต่ไม่บวกระยะ
      _track.add(pt);
    }

    // หมุดปัจจุบัน
    _markers.removeWhere((m) => m.markerId == _runnerId);
    _markers.add(Marker(
      markerId: _runnerId,
      position: pt,
      infoWindow: const InfoWindow(title: 'ตำแหน่งปัจจุบัน'),
      icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueAzure),
    ));

    // วาดเส้นระหว่างวิ่ง (ถ้าเปิด)
    if (_drawRealtime) {
      _polylines = {
        Polyline(
          polylineId: const PolylineId('track'),
          points: List<LatLng>.from(_track),
          color: Colors.redAccent,
          width: 6,
          geodesic: true,
        ),
      };
    }

    // ความเร็วช่วงสั้น ๆ
    final now = DateTime.now();
    _samples.add(_Sample(pt, now));
    final cutoff = now.subtract(Duration(seconds: _windowSec));
    while (_samples.isNotEmpty && _samples.first.t.isBefore(cutoff)) {
      _samples.removeAt(0);
    }
    double windowDist = 0.0;
    for (int i = 1; i < _samples.length; i++) {
      windowDist += Geolocator.distanceBetween(
        _samples[i - 1].pt.latitude, _samples[i - 1].pt.longitude,
        _samples[i].pt.latitude,   _samples[i].pt.longitude,
      );
    }
    final windowDur = _samples.isNotEmpty
        ? now.difference(_samples.first.t).inMilliseconds / 1000.0
        : 0.0;
    _currentSpeedMs = (windowDur > 0) ? (windowDist / windowDur) : 0.0;
    if (_currentSpeedMs.isFinite && _currentSpeedMs > _maxSpeedMs) {
      _maxSpeedMs = _currentSpeedMs;
    }

    // กล้องตาม
    if (_autoFollow) {
      if (DateTime.now().difference(_lastCameraMoveAt).inMilliseconds > 250) {
        mapController.moveCamera(CameraUpdate.newLatLng(pt));
        _lastCameraMoveAt = DateTime.now();
      }
    }

    // Split ทุก 1 กม.
    while (_distanceKm >= _nextSplitKm) {
      final lapSec = _elapsedSec - _elapsedAtLastSplit;
      if (_isRun) {
        final pace = _formatPaceFromDistanceTime(1000.0, lapSec);
        _showSplitToast('กิโลเมตรที่ ${_nextSplitKm.toInt()}',
            'เวลา ${_formatHMS(lapSec)} • เพซ $pace');
        _speak('ครบกิโลเมตรที่ ${_nextSplitKm.toInt()} เวลา ${_formatHMS(lapSec)} เพซ $pace');
      } else {
        final kmh = _kmhFromDistanceTime(1000.0, lapSec).toStringAsFixed(1);
        _showSplitToast('กิโลเมตรที่ ${_nextSplitKm.toInt()}',
            'เวลา ${_formatHMS(lapSec)} • ความเร็วเฉลี่ย $kmh km/h');
        _speak('ครบกิโลเมตรที่ ${_nextSplitKm.toInt()} เวลา ${_formatHMS(lapSec)} ความเร็วเฉลี่ย $kmh กิโลเมตรต่อชั่วโมง');
      }
      _elapsedAtLastSplit = _elapsedSec;
      _nextSplitKm += 1.0;
    }

    if (mounted) setState(() {});
  }

  // Helpers
  double get _distanceKm => _totalMeters / 1000.0;
  double get _avgSpeedKmh =>
      _elapsedSec <= 0 ? 0.0 : (_totalMeters / _elapsedSec) * 3.6;
  double get _maxSpeedKmh => _maxSpeedMs * 3.6;

  String _formatHMS(int sec) {
    final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, s = sec % 60;
    return h > 0
        ? '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}'
        : '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  String _formatPace() {
    final km = _distanceKm;
    if (km <= 0.0 || _elapsedSec <= 0) return '—';
    final secPerKm = (_elapsedSec / km).round();
    final m = secPerKm ~/ 60, s = secPerKm % 60;
    return '$m:${s.toString().padLeft(2, '0')}/km';
  }

  String _formatPaceFromSpeedMs(double speedMs) {
    if (speedMs <= 0) return '—';
    final secPerKm = 1000.0 / speedMs;
    final m = secPerKm ~/ 60, s = (secPerKm % 60).round();
    return '$m:${s.toString().padLeft(2, '0')}/km';
  }

  String _formatPaceFromDistanceTime(double meters, int seconds) {
    if (meters <= 0 || seconds <= 0) return '—';
    final secPerKm = seconds / (meters / 1000.0);
    final m = secPerKm ~/ 60, s = (secPerKm % 60).round();
    return '$m:${s.toString().padLeft(2, '0')}/km';
  }

  double _kmhFromDistanceTime(double meters, int seconds) {
    if (meters <= 0 || seconds <= 0) return 0.0;
    return (meters / seconds) * 3.6;
  }

  String _kmStr(double km) => km.toStringAsFixed(km < 10 ? 2 : 1);
  String _spdStr(double kmh) => kmh.toStringAsFixed(1);

  List<LatLng> _buildSavedPath(List<LatLng> src,
      {double minGapMeters = 8, int maxPoints = 2000}) {
    if (src.isEmpty) return [];
    final out = <LatLng>[];
    LatLng? last;
    for (final p in src) {
      if (last == null) {
        out.add(p);
        last = p;
        continue;
      }
      final d = Geolocator.distanceBetween(
          last.latitude, last.longitude, p.latitude, p.longitude);
      if (d >= minGapMeters) {
        out.add(p);
        last = p;
      }
      if (out.length >= maxPoints) break;
    }
    if (out.isEmpty || out.last != src.last) out.add(src.last);
    return out;
  }

  // ---------- History helpers ----------
  Future<void> _loadHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList('runs') ?? [];
    _history = list.map((e) => RunRecord.fromJson(jsonDecode(e))).toList();
    if (mounted) setState(() {});
  }

  Future<void> _saveRecord(RunRecord rec) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList('runs') ?? [];
    list.add(jsonEncode(rec.toJson()));
    await prefs.setStringList('runs', list);
    _history.insert(0, rec);
  }

  Future<void> _persistHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final list = _history.map((r) => jsonEncode(r.toJson())).toList();
    await prefs.setStringList('runs', list);
  }

  Future<void> _deleteRecordAt(int index) async {
    if (index < 0 || index >= _history.length) return;
    setState(() => _history.removeAt(index));
    await _persistHistory();
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('ลบรายการแล้ว')));
    }
  }

  Future<void> _clearHistory() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('ลบประวัติทั้งหมด?'),
        content: const Text('คุณต้องการลบประวัติการออกกำลังกายทั้งหมดหรือไม่'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('ยกเลิก')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('ลบทั้งหมด')),
        ],
      ),
    );
    if (ok != true) return;

    setState(() => _history.clear());
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('runs', []);
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('ลบประวัติทั้งหมดแล้ว')));
    }
  }

  // ---------------- UI ----------------
  @override
  void dispose() {
    _timer?.cancel();
    _posSub?.cancel();
    _gpsWatch?.cancel();
    _splitHideTimer?.cancel();
    _tts.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: const Icon(Icons.map, color: Colors.white),
        title: const Text('Mapp', style: TextStyle(color: Colors.white)),
        backgroundColor: Colors.deepOrangeAccent,
        actions: [
          IconButton(
            onPressed: _showHistorySheet,
            icon: const Icon(Icons.history, color: Colors.white),
            tooltip: 'ประวัติ',
          ),
        ],
      ),
      body: FutureBuilder<LatLng>(
        future: _initialCameraFuture,
        builder: (context, snap) {
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final target = snap.data!;
          const zoom = 16.0;

          return Stack(
            children: [
              GoogleMap(
                onMapCreated: _onMapCreated,
                initialCameraPosition: CameraPosition(target: target, zoom: zoom),
                markers: _markers,
                polylines: Set<Polyline>.from(_polylines),
                myLocationButtonEnabled: _gpsReady,
                myLocationEnabled: _gpsReady,
                zoomControlsEnabled: false,
                onCameraMoveStarted: () {
                  if (_isRunning) _autoFollow = false;
                },
              ),

              // Split banner
              Positioned(
                top: 80,
                left: 16,
                right: 16,
                child: IgnorePointer(
                  child: AnimatedSlide(
                    duration: const Duration(milliseconds: 250),
                    offset: _splitVisible ? Offset.zero : const Offset(0, -0.1),
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 250),
                      opacity: _splitVisible ? 1 : 0,
                      child: _SplitBanner(title: _splitTitle, subtitle: _splitSubtitle),
                    ),
                  ),
                ),
              ),

              if (_isRunning)
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 100,
                  child: _buildStatsCard(),
                ),

              Positioned(
                left: 12,
                right: 12,
                bottom: 20,
                child: _buildControls(),
              ),

              if (_isRunning && !_autoFollow)
                Positioned(
                  right: 16,
                  bottom: 180,
                  child: FloatingActionButton.small(
                    heroTag: 'recenter',
                    onPressed: () {
                      _autoFollow = true;
                      if (_track.isNotEmpty) {
                        mapController.animateCamera(
                            CameraUpdate.newLatLng(_track.last));
                      }
                      setState(() {});
                    },
                    child: const Icon(Icons.my_location),
                  ),
                ),

              if (!_isRunning)
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 100,
                  child: Card(
                    elevation: 4,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      child: Row(
                        children: [
                          const Text('โหมด:  '),
                          ChoiceChip(
                            label: const Text('วิ่ง'),
                            selected: _isRun,
                            onSelected: (v) {
                              if (v) setState(() => _mode = WorkoutType.run);
                            },
                          ),
                          const SizedBox(width: 8),
                          ChoiceChip(
                            label: const Text('ปั่นจักรยาน'),
                            selected: !_isRun,
                            onSelected: (v) {
                              if (v) setState(() => _mode = WorkoutType.ride);
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildStatsCard() {
    return Card(
      elevation: 4,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_formatHMS(_elapsedSec),
                style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                _statTile('ระยะ', '${_kmStr(_distanceKm)} km'),
                _statTile('Max', '${_spdStr(_maxSpeedKmh)} km/h'),
              ],
            ),
            const SizedBox(height: 6),
            if (_isRun)
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  _statTile('Pace', _formatPace()),
                  _statTile('Pace Now', _currentPaceStr),
                ],
              )
            else
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  _statTile('Avg', '${_spdStr(_avgSpeedKmh)} km/h'),
                  _statTile('Speed Now', '${_spdStr(_currentSpeedKmh)} km/h'),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _statTile(String title, String value) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(color: Colors.grey)),
          const SizedBox(height: 4),
          Text(value, style: const TextStyle(fontWeight: FontWeight.w600)),
        ],
      );

  Widget _buildControls() {
    final startBtn = ElevatedButton.icon(
      onPressed: _isRunning ? null : _startRun,
      icon: const Icon(Icons.play_arrow),
      label: const Text('เริ่มติดตาม'),
      style: ElevatedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
    );
    final pauseBtn = ElevatedButton.icon(
      onPressed: (_isRunning && !_isPaused) ? _pauseRun : null,
      icon: const Icon(Icons.pause),
      label: const Text('พัก'),
      style: ElevatedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
    );
    final resumeBtn = ElevatedButton.icon(
      onPressed: (_isRunning && _isPaused) ? _resumeRun : null,
      icon: const Icon(Icons.play_arrow),
      label: const Text('ต่อ'),
      style: ElevatedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
    );
    final stopBtn = ElevatedButton.icon(
      onPressed: _isRunning ? _stopRun : null,
      icon: const Icon(Icons.stop),
      label: const Text('หยุด & บันทึก'),
      style: ElevatedButton.styleFrom(
        minimumSize: const Size.fromHeight(48),
        backgroundColor: Colors.redAccent,
      ),
    );

    if (!_isRunning) return startBtn;

    return Row(
      children: [
        Expanded(child: _isPaused ? resumeBtn : pauseBtn),
        const SizedBox(width: 12),
        Expanded(child: stopBtn),
      ],
    );
  }

  void _showHistorySheet() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            if (_history.isEmpty) {
              return const Padding(
                padding: EdgeInsets.all(16),
                child: Text('ยังไม่มีประวัติการออกกำลังกาย'),
              );
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text('ประวัติ',
                            style: TextStyle(fontWeight: FontWeight.w600)),
                      ),
                      TextButton.icon(
                        onPressed: () async {
                          await _clearHistory();
                          setModalState(() {});
                          Navigator.pop(ctx);
                        },
                        icon: const Icon(Icons.delete_forever, color: Colors.redAccent),
                        label: const Text('ลบทั้งหมด',
                            style: TextStyle(color: Colors.redAccent)),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 4),
                Expanded(
                  child: ListView.separated(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    itemCount: _history.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final r = _history[i];
                      final kindIcon =
                          r.isRun ? Icons.directions_run : Icons.directions_bike;
                      final mainLabel = r.isRun ? 'Pace' : 'Avg';
                      final mainValue = r.isRun
                          ? r.paceString
                          : '${r.avgSpeedKmh.toStringAsFixed(1)} km/h';
                      return Dismissible(
                        key: Key('run-${r.start.millisecondsSinceEpoch}'),
                        direction: DismissDirection.endToStart,
                        background: Container(
                          alignment: Alignment.centerRight,
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          color: Colors.redAccent.withOpacity(0.1),
                          child: const Icon(Icons.delete, color: Colors.redAccent),
                        ),
                        confirmDismiss: (_) async {
                          return await showDialog<bool>(
                            context: context,
                            builder: (_) => AlertDialog(
                              title: const Text('ลบรายการนี้?'),
                              content: const Text('คุณต้องการลบประวัติรายการนี้หรือไม่'),
                              actions: [
                                TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('ยกเลิก')),
                                TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('ลบ')),
                              ],
                            ),
                          );
                        },
                        onDismissed: (_) async {
                          await _deleteRecordAt(i);
                          setModalState(() {});
                        },
                        child: ListTile(
                          onTap: () => _openRecordDetail(r),
                          leading: Icon(kindIcon),
                          title: Text(
                              '${r.isRun ? 'Run' : 'Ride'} · ${_kmStr(r.distanceMeters / 1000)} km · ${_formatHMS(r.durationSec)}'),
                          subtitle: Text(
                            '$mainLabel $mainValue · Max ${_spdStr(r.maxSpeedKmh)} km/h\n${r.start.toLocal()}',
                            maxLines: 2,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                        ),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _openRecordDetail(RunRecord r) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading:
                    Icon(r.isRun ? Icons.directions_run : Icons.directions_bike),
                title: Text(
                    '${r.isRun ? "Run" : "Ride"} · ${_kmStr(r.distanceMeters / 1000)} km · ${_formatHMS(r.durationSec)}'),
                subtitle: Text(
                  r.isRun
                      ? 'Pace ${r.paceString} · Max ${_spdStr(r.maxSpeedKmh)} km/h'
                      : 'Avg ${_spdStr(r.avgSpeedKmh)} km/h · Max ${_spdStr(r.maxSpeedKmh)} km/h',
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 240,
                child: r.path.isEmpty
                    ? const Center(child: Text('ไม่มีเส้นทางสำหรับรายการนี้'))
                    : _HistoryMiniMap(path: r.path),
              ),
              const SizedBox(height: 12),
            ],
          ),
        );
      },
    );
  }
}

// ---------- Model ----------
class RunRecord {
  final String type; // 'run' หรือ 'ride'
  final DateTime start;
  final int durationSec;
  final double distanceMeters; // m
  final double maxSpeedMs;     // m/s
  final List<LatLng> path;

  bool get isRun => type == 'run';

  RunRecord({
    required this.type,
    required this.start,
    required this.durationSec,
    required this.distanceMeters,
    required this.maxSpeedMs,
    required this.path,
  });

  double get avgSpeedKmh =>
      durationSec <= 0 ? 0.0 : (distanceMeters / durationSec) * 3.6;
  double get maxSpeedKmh => maxSpeedMs * 3.6;

  String get paceString {
    if (distanceMeters <= 0 || durationSec <= 0) return '—';
    final km = distanceMeters / 1000.0;
    final secPerKm = durationSec / km;
    final m = secPerKm ~/ 60;
    final s = (secPerKm % 60).round();
    return '$m:${s.toString().padLeft(2, '0')}/km';
  }

  Map<String, dynamic> toJson() => {
        'type': type,
        'start': start.toIso8601String(),
        'durationSec': durationSec,
        'distanceMeters': distanceMeters,
        'maxSpeedMs': maxSpeedMs,
        'path': path.map((e) => [e.latitude, e.longitude]).toList(),
      };

  factory RunRecord.fromJson(Map<String, dynamic> j) => RunRecord(
        type: (j['type'] ?? 'run') as String,
        start: DateTime.tryParse(j['start'] ?? '') ?? DateTime.now(),
        durationSec: (j['durationSec'] ?? 0) as int,
        distanceMeters: (j['distanceMeters'] ?? 0.0) * 1.0,
        maxSpeedMs: (j['maxSpeedMs'] ?? 0.0) * 1.0,
        path: ((j['path'] ?? []) as List)
            .map((p) => LatLng((p as List)[0] * 1.0, p[1] * 1.0))
            .toList(),
      );
}

/// ---------- Mini map ----------
class _HistoryMiniMap extends StatefulWidget {
  final List<LatLng> path;
  const _HistoryMiniMap({required this.path});

  @override
  State<_HistoryMiniMap> createState() => _HistoryMiniMapState();
}

class _HistoryMiniMapState extends State<_HistoryMiniMap> {
  GoogleMapController? _ctrl;
  final Set<Polyline> _pls = {};
  final Set<Marker> _mks = {};

  @override
  void initState() {
    super.initState();
    _pls.add(Polyline(
      polylineId: const PolylineId('hist'),
      points: widget.path,
      color: Colors.blue,
      width: 4,
    ));
    if (widget.path.isNotEmpty) {
      _mks.add(Marker(
        markerId: const MarkerId('start'),
        position: widget.path.first,
        infoWindow: const InfoWindow(title: 'Start'),
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueGreen),
      ));
      _mks.add(Marker(
        markerId: const MarkerId('finish'),
        position: widget.path.last,
        infoWindow: const InfoWindow(title: 'Finish'),
        icon: BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    final initial = widget.path.isNotEmpty
        ? widget.path.first
        : const LatLng(13.7563, 100.5018);
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Stack(
        children: [
          GoogleMap(
            onMapCreated: (c) async {
              _ctrl = c;
              await Future.delayed(const Duration(milliseconds: 300));
              _fitBounds();
            },
            initialCameraPosition: CameraPosition(target: initial, zoom: 14),
            polylines: _pls,
            markers: _mks,
            myLocationButtonEnabled: false,
            zoomControlsEnabled: false,
            scrollGesturesEnabled: true,
            tiltGesturesEnabled: false,
            rotateGesturesEnabled: false,
            mapToolbarEnabled: false,
          ),
          Positioned(
            right: 8,
            bottom: 8,
            child: Material(
              color: Colors.white,
              shape: const CircleBorder(),
              child: IconButton(
                icon: const Icon(Icons.center_focus_strong),
                onPressed: _fitBounds,
                tooltip: 'ศูนย์กลางเส้นทาง',
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _fitBounds() async {
    if (_ctrl == null || widget.path.length < 2) return;
    double minLat = widget.path.first.latitude,
        maxLat = widget.path.first.latitude,
        minLng = widget.path.first.longitude,
        maxLng = widget.path.first.longitude;
    for (final p in widget.path) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLng) minLng = p.longitude;
      if (p.longitude > maxLng) maxLng = p.longitude;
    }
    final bounds = LatLngBounds(
      southwest: LatLng(minLat, minLng),
      northeast: LatLng(maxLat, maxLng),
    );
    try {
      await _ctrl!.animateCamera(
        CameraUpdate.newLatLngBounds(bounds, 36),
      );
    } catch (_) {}
  }
}

/// ====== Split banner widget ======
class _SplitBanner extends StatelessWidget {
  final String title;
  final String subtitle;
  const _SplitBanner({required this.title, required this.subtitle});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: [
          Colors.deepPurple.withOpacity(0.92),
          Colors.indigo.withOpacity(0.92),
        ]),
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.18),
            blurRadius: 12,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          const CircleAvatar(
            radius: 18,
            backgroundColor: Colors.white,
            child: Icon(Icons.flag, color: Colors.deepPurple),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                    )),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
