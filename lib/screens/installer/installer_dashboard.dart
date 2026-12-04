import 'dart:async';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../../models/user_model.dart';
import '../../services/auth_service.dart';
import '../../services/firestore_service.dart';
import '../auth/login_screen.dart';
import '../../widgets/epic_week_header.dart';
import '../../widgets/offline_banner.dart';
import 'package:intl/intl.dart';
import '../../services/app_strings.dart';
import '../../services/notification_service.dart';
import '../../services/location_service.dart';
import '../../widgets/missed_clock_out_checker.dart';

class InstallerDashboard extends StatefulWidget {
  final UserModel user;
  const InstallerDashboard({super.key, required this.user});

  @override
  State<InstallerDashboard> createState() => _InstallerDashboardState();
}

class _InstallerDashboardState extends State<InstallerDashboard>
    with MissedClockOutChecker {
  final AuthService _authService = AuthService();
  final FirestoreService _firestoreService = FirestoreService();
  final FirebaseFirestore _db = FirebaseFirestore.instance;

  bool _isLoading = false;
  bool _isClockedIn = false;
  bool _isOnLunch = false;
  bool _hasHadLunch = false;
  bool _isDayComplete = false;
  String? _currentAreaId;
  String? _currentAreaName;
  String? _currentProjectName;
  List<Map<String, dynamic>> _timeEntries = [];
  DateTime? _lunchStartTime;
  DateTime _selectedDay = DateTime.now();

  bool get _isViewingToday {
    final now = DateTime.now();
    return _selectedDay.year == now.year &&
        _selectedDay.month == now.month &&
        _selectedDay.day == now.day;
  }

  // Area crew day info
  double _areaCrewDaysTotal = 0;
  double _areaCrewDaysConsumed = 0;
  int _areaPeopleCount = 0;

  @override
  void initState() {
    super.initState();
    _loadTodaysState();
    startMissedClockOutChecks();
    _watchTodaysCrew();
  }

  @override
  void dispose() {
    _todayLogsSub?.cancel();
    stopMissedClockOutChecks();
    super.dispose();
  }

  /// Everyone's last area today (user id → areaId of their latest entry),
  /// so the crew-days card counts the same heads as the foreman's and
  /// supervisor's rosters — people actually in the area, not just the
  /// assignment list.
  Map<String, String?> _todayLastAreaOf = {};
  StreamSubscription? _todayLogsSub;

  void _watchTodaysCrew() {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    _todayLogsSub = _db
        .collection('daily_logs')
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .snapshots()
        .listen((snapshot) {
          final map = <String, String?>{};
          for (final doc in snapshot.docs) {
            final data = doc.data();
            final uid = data['installer_id'] as String?;
            final entries = List<Map<String, dynamic>>.from(
              data['time_entries'] ?? [],
            );
            if (uid != null && entries.isNotEmpty) {
              map[uid] = entries.last['areaId'] as String?;
            }
          }
          if (mounted) setState(() => _todayLastAreaOf = map);
        });
  }

  /// Heads in [areaId] today: assigned people (unless their last entry is
  /// in a different area) plus anyone whose last entry is here. Mirrors the
  /// crew roster's count exactly.
  int _areaHeadCount(String areaId, List<String> assigned) {
    final people = <String>{
      for (final id in assigned)
        if (_todayLastAreaOf[id] == null || _todayLastAreaOf[id] == areaId) id,
      for (final e in _todayLastAreaOf.entries)
        if (e.value == areaId) e.key,
    };
    return people.length;
  }

  @override
  String get checkerUserId => widget.user.id;

  @override
  void onMissedClockOutSaved() {
    setState(() {
      _isClockedIn = false;
      _isOnLunch = false;
      _lunchStartTime = null;
      _currentAreaId = null;
      _currentAreaName = null;
      _currentProjectName = null;
    });
    _loadTodaysState();
  }

  /// (Re)schedules both local reminders from today's state, using the
  /// standing hours of the site worked (or assigned): clock-out nudge at
  /// end + 30 min while clocked in, clock-in nudge at start + 15 min when
  /// a work day is coming and no entry exists yet.
  Future<void> _syncReminders({
    required List<Map<String, dynamic>> entries,
    required bool isClockedIn,
  }) async {
    try {
      // Site: today's last entry, or the assigned area's project.
      String? projectId = entries.isNotEmpty
          ? entries.last['projectId'] as String?
          : null;
      String siteName = entries.isNotEmpty
          ? (entries.last['projectName'] as String? ?? '')
          : '';
      projectId ??= await _firestoreService.assignedProjectIdFor(
        widget.user.id,
      );
      if (projectId == null) {
        NotificationService.syncClockOutReminder(isClockedIn: isClockedIn);
        NotificationService.cancelClockInReminder();
        return;
      }
      final hours = await _firestoreService.getProjectWorkHours(projectId);

      NotificationService.syncClockOutReminder(
        isClockedIn: isClockedIn,
        workEnd: hours.end,
      );
      NotificationService.syncClockInReminder(
        workStart: hours.start,
        alreadyInToday: entries.isNotEmpty,
        siteName: siteName,
      );
    } catch (e) {
      debugPrint('Reminder sync failed: $e');
    }
  }

  Future<void> _loadTodaysState() async {
    try {
      final log = await _firestoreService.getTodaysLog(widget.user.id);
      if (log == null) {
        NotificationService.cancelClockOutReminder();
        _syncReminders(entries: const [], isClockedIn: false);
        return;
      }

      final entries = List<Map<String, dynamic>>.from(
        log['time_entries'] ?? [],
      );
      final hasOpenEntry =
          entries.isNotEmpty && entries.last['clockOut'] == null;

      _syncReminders(
        entries: entries,
        isClockedIn: hasOpenEntry && !(log['is_day_complete'] ?? false),
      );
      if (!mounted) return;

      setState(() {
        _timeEntries = entries;
        _isDayComplete = log['is_day_complete'] ?? false;
        _isOnLunch = log['is_on_lunch'] ?? false;
        _hasHadLunch = log['lunch_end'] != null;
        final lunchStart = (log['lunch_start'] as Timestamp?)?.toDate();
        if (lunchStart != null && _isOnLunch) {
          _lunchStartTime = lunchStart;
        }

        if (hasOpenEntry) {
          _isClockedIn = true;
          _currentAreaId = entries.last['areaId'] as String?;
          _currentAreaName = entries.last['areaName'] as String?;
          _currentProjectName = entries.last['projectName'] as String?;
        }
      });

      if (_currentAreaId != null) {
        _loadAreaInfo(_currentAreaId!);
      }
    } catch (e) {
      debugPrint('Failed to load today\'s state: $e');
    }
  }

  /// 2.0 → "2", 2.35 → "2.4".
  String _fmtCrewDays(double v) => v == v.roundToDouble()
      ? v.toStringAsFixed(0)
      : v.toStringAsFixed(1);

  Future<void> _loadAreaInfo(String areaId) async {
    try {
      final doc = await _db.collection('areas').doc(areaId).get();
      if (!doc.exists || !mounted) return;
      final data = doc.data() as Map<String, dynamic>;
      setState(() {
        _areaCrewDaysTotal = (data['totalCrewDays'] ?? 0).toDouble();
        _areaCrewDaysConsumed = (data['consumedCrewDays'] ?? 0).toDouble();
        _areaPeopleCount = (data['assignedPeople'] as List?)?.length ?? 0;
      });
    } catch (e) {
      debugPrint('Failed to load area info: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    AppStrings.watch(context);
    return Scaffold(
      backgroundColor: Colors.white,
      body: Column(
        children: [
          const OfflineBanner(),
          EpicWeekHeader(
            userName: widget.user.name,
            userRole: widget.user.role,
            onDaySelected: (day) {
              setState(() => _selectedDay = day);
            },
            onAvatarTap: _showProfileSheet,
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // ─── Past day view (tapped a previous day) ──
                  if (!_isViewingToday) ...[
                    _buildPastDayView(),
                  ]
                  // ─── Day complete: same card style as history ──
                  else if (_isDayComplete) ...[
                    Builder(
                      builder: (context) {
                        // Pull the last snapshot of crew days from today's entries
                        double? crewDaysLeft;
                        for (final e in _timeEntries.reversed) {
                          if (e['crewDaysLeftAfter'] != null) {
                            crewDaysLeft = (e['crewDaysLeftAfter'] as num)
                                .toDouble();
                            break;
                          }
                        }

                        return Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: Colors.green.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: Colors.green.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Icon(
                                    Icons.check_circle,
                                    color: Colors.black87,
                                    size: 22,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    AppStrings.dayComplete,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 15,
                                      color: Colors.green,
                                    ),
                                  ),
                                ],
                              ),
                              if (crewDaysLeft != null) ...[
                                const SizedBox(height: 10),
                                Text(
                                  tr(
                                    '${crewDaysLeft.toStringAsFixed(1)} crew days to go',
                                    'Faltan ${crewDaysLeft.toStringAsFixed(1)} días de cuadrilla',
                                  ),
                                  style: const TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w800,
                                    color: Colors.black87,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 4),
                    Center(
                      child: TextButton.icon(
                        onPressed: _resumeDay,
                        icon: const Icon(
                          Icons.undo,
                          size: 18,
                          color: Colors.black54,
                        ),
                        label: Text(
                          tr(
                            'Finished by mistake? Resume day',
                            '¿Terminaste por error? Reanudar el día',
                          ),
                          style: const TextStyle(
                            color: Colors.black54,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (_timeEntries.isNotEmpty) _buildTodayEntries(),
                  ]
                  // ─── Active work flow ───────────────────
                  else ...[
                    // Today's time entries
                    if (_timeEntries.isNotEmpty) _buildTodayEntries(),

                    // Crew days info when clocked in
                    if (_isClockedIn && _currentAreaId != null) ...[
                      const SizedBox(height: 16),
                      _buildCrewDaysCard(),
                    ],

                    const SizedBox(height: 16),

                    // Currently on lunch (still clocked in — just paused)
                    if (_isOnLunch) ...[
                      _buildClockOutSection(),
                      const SizedBox(height: 12),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: Colors.grey[500],
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.lunch_dining,
                              color: Colors.white,
                              size: 22,
                            ),
                            const SizedBox(width: 10),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  tr('On Lunch Break', 'En el almuerzo'),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 15,
                                    color: Colors.white,
                                  ),
                                ),
                                if (_lunchStartTime != null)
                                  Text(
                                    tr(
                                      'Started at ${_formatTime(_lunchStartTime!)}',
                                      'Empezó a las ${_formatTime(_lunchStartTime!)}',
                                    ),
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Colors.white70,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                      _buildPillButton(
                        label: tr('end lunch', 'terminar almuerzo'),
                        color: Colors.grey[600]!,
                        onTap: _endLunch,
                      ),
                    ]
                    // Clock in (select area) — when not clocked in and not on lunch
                    else if (!_isClockedIn && !_isOnLunch)
                      _buildClockInSection()
                    // Clocked in — show working banner + start lunch + clock out
                    else if (_isClockedIn) ...[
                      _buildClockOutSection(),
                      if (!_hasHadLunch) ...[
                        const SizedBox(height: 12),
                        _buildPillButton(
                          label: tr('start lunch', 'iniciar almuerzo'),
                          color: Colors.grey[500]!,
                          onTap: _startLunchFromArea,
                        ),
                      ],
                      const SizedBox(height: 12),
                      _buildPillButton(
                        label: tr('clock out', 'registrar salida'),
                        color: Colors.black87,
                        onTap: _showClockOutDialog,
                      ),
                    ],

                    // Finish day (after last clock out — no photo needed)
                    if (!_isClockedIn &&
                        !_isOnLunch &&
                        _timeEntries.isNotEmpty &&
                        !_isDayComplete) ...[
                      const SizedBox(height: 20),
                      _buildPillButton(
                        label: tr('finish day', 'terminar el día'),
                        color: Colors.black87,
                        onTap: _finishDay,
                      ),
                    ],
                  ],

                  const SizedBox(height: 24),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════
  // CREW DAYS CARD
  // ═══════════════════════════════════════════════════════════

  Widget _buildCrewDaysCard() {
    if (_currentAreaId == null) return const SizedBox.shrink();

    return StreamBuilder<DocumentSnapshot>(
      stream: _db.collection('areas').doc(_currentAreaId).snapshots(),
      builder: (context, snapshot) {
        // Fall back to last loaded values while waiting
        double total = _areaCrewDaysTotal;
        double consumed = _areaCrewDaysConsumed;
        int peopleCount = _areaPeopleCount;

        if (snapshot.hasData && snapshot.data!.exists) {
          final data = snapshot.data!.data() as Map<String, dynamic>;
          total = (data['totalCrewDays'] ?? 0).toDouble();
          consumed = (data['consumedCrewDays'] ?? 0).toDouble();
          peopleCount = _areaHeadCount(
            _currentAreaId!,
            List<String>.from(data['assignedPeople'] ?? []),
          );
        }

        final remaining = total - consumed;
        final progress = total > 0 ? (consumed / total).clamp(0.0, 1.0) : 0.0;

        // Urgency colors: purple → orange → red as time runs out
        // Card color follows budget consumed (black → orange → red). No
        // wording badge: hours burned say nothing about tile installed.
        final Color cardColor = progress >= 0.75
            ? const Color(0xFFD32F2F)
            : progress >= 0.5
            ? const Color(0xFFEF6C00)
            : Colors.black87;

        return Center(
          child: FractionallySizedBox(
            widthFactor: 0.9,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: cardColor,
                borderRadius: BorderRadius.circular(14),
                boxShadow: [
                  BoxShadow(
                    color: cardColor.withValues(alpha: 0.4),
                    blurRadius: 10,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _currentAreaName ??
                                  tr('Current Area', 'Área actual'),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              _currentProjectName ?? '',
                              style: const TextStyle(
                                color: Colors.white60,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),

                  // ─── THE BIG COUNTDOWN ───
                  Center(
                    child: Column(
                      children: [
                        // Remaining / original budget, raw crew days —
                        // the same arithmetic every dashboard shows.
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            // Original budget first, then what's left.
                            '${_fmtCrewDays(total)} / ${_fmtCrewDays(remaining)}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 42,
                              fontWeight: FontWeight.w900,
                              height: 1.0,
                              letterSpacing: -1,
                            ),
                          ),
                        ),
                        Text(
                          tr('CREW DAYS LEFT', 'DÍAS DE CUADRILLA RESTANTES'),
                          style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.85),
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 2.0,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),

                  // Progress bar
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: progress,
                      backgroundColor: Colors.white.withValues(alpha: 0.25),
                      valueColor: const AlwaysStoppedAnimation<Color>(
                        Colors.white,
                      ),
                      minHeight: 6,
                    ),
                  ),
                  const SizedBox(height: 6),

                  // Bottom row
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.people,
                            color: Colors.white70,
                            size: 14,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            tr(
                              '$peopleCount working',
                              '$peopleCount trabajando',
                            ),
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ═══════════════════════════════════════════════════════════
  // CLOCK IN — SELECT AREA
  // ═══════════════════════════════════════════════════════════

  Widget _buildClockInSection() {
    return StreamBuilder<QuerySnapshot>(
      stream: _db
          .collection('areas')
          .where('assignedPeople', arrayContains: widget.user.id)
          .where('status', isEqualTo: 'active')
          .snapshots(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(20),
              child: CircularProgressIndicator(color: Colors.black87),
            ),
          );
        }

        final allAreas =
            snapshot.data?.docs
                .map(
                  (doc) => {
                    'id': doc.id,
                    ...doc.data() as Map<String, dynamic>,
                  },
                )
                .toList() ??
            [];

        // Filter out areas already clocked out of today (one session per area per day)
        final completedAreaIds = _timeEntries
            .where((e) => e['clockOut'] != null)
            .map((e) => e['areaId'] as String?)
            .whereType<String>()
            .toSet();

        final areas = allAreas
            .where((a) => !completedAreaIds.contains(a['id']))
            .toList();

        if (areas.isEmpty) {
          final allDone = allAreas.isNotEmpty;
          return Container(
            width: double.infinity,
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              children: [
                Icon(
                  allDone ? Icons.task_alt : Icons.location_off,
                  size: 48,
                  color: allDone ? Colors.black54 : Colors.grey[300],
                ),
                const SizedBox(height: 12),
                Text(
                  allDone
                      ? tr(
                          'All areas done for today',
                          'Todas las áreas terminadas por hoy',
                        )
                      : tr('No areas assigned', 'No tienes áreas asignadas'),
                  style: TextStyle(
                    fontSize: 16,
                    color: Colors.grey[500],
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  allDone
                      ? tr(
                          'Tap finish day below when you\'re done',
                          'Toca terminar el día abajo cuando acabes',
                        )
                      : tr(
                          'Ask your Supervisor to assign you to an area',
                          'Pídele a tu supervisor que te asigne un área',
                        ),
                  style: TextStyle(fontSize: 13, color: Colors.grey[400]),
                ),
              ],
            ),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _timeEntries.isEmpty
                  ? tr(
                      'Clock in to start your day',
                      'Registra tu entrada para empezar el día',
                    )
                  : tr(
                      'Clock in to another area',
                      'Registra tu entrada en otra área',
                    ),
              style: TextStyle(fontSize: 14, color: Colors.grey[600]),
            ),
            const SizedBox(height: 10),
            ...areas.map((area) => _buildAreaClockInCard(area)),
          ],
        );
      },
    );
  }

  Widget _buildAreaClockInCard(Map<String, dynamic> area) {
    final areaName = area['name'] ?? '';
    final projectName = area['projectName'] ?? '';
    final totalCrewDays = (area['totalCrewDays'] ?? 0).toDouble();
    final consumed = (area['consumedCrewDays'] ?? 0).toDouble();
    final peopleCount = (area['assignedPeople'] as List?)?.length ?? 0;
    final pairs = peopleCount / 2;
    final remaining = totalCrewDays - consumed;
    final crewDaysLeft = pairs > 0 ? remaining / pairs : remaining;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      child: GestureDetector(
        onTap: _isLoading ? null : () => _clockIn(area),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.black87.withValues(alpha: 0.2)),
          ),
          child: Row(
            children: [
              CircleAvatar(
                backgroundColor: Colors.black87.withValues(alpha: 0.1),
                child: const Icon(
                  Icons.location_on,
                  color: Colors.black87,
                  size: 20,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      areaName,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      tr(
                        '$projectName • ${crewDaysLeft.toStringAsFixed(1)} crew days left',
                        '$projectName • ${crewDaysLeft.toStringAsFixed(1)} días de cuadrilla restantes',
                      ),
                      style: TextStyle(fontSize: 12, color: Colors.grey[500]),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  tr('clock in', 'registrar entrada'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════
  // CLOCK OUT — WITH DESCRIPTION
  // ═══════════════════════════════════════════════════════════

  Widget _buildClockOutSection() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.grey[700],
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          const Icon(Icons.work, color: Colors.white, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr(
                    'Working at $_currentAreaName',
                    'Trabajando en $_currentAreaName',
                  ),
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 15,
                    color: Colors.white,
                  ),
                ),
                Text(
                  _currentProjectName ?? '',
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════
  // TODAY'S TIME ENTRIES
  // ═══════════════════════════════════════════════════════════

  Widget _buildTodayEntries() {
    // Only show COMPLETED sessions — the active area is already shown
    // in the crew days card + working banner below.
    final completedEntries = _timeEntries
        .where((e) => e['clockOut'] != null)
        .toList();

    if (completedEntries.isEmpty) return const SizedBox.shrink();

    // Group entries by area
    final Map<String, List<Map<String, dynamic>>> areaGroups = {};
    for (final entry in completedEntries) {
      final areaName =
          entry['areaName'] as String? ?? tr('Unknown', 'Desconocida');
      areaGroups.putIfAbsent(areaName, () => []).add(entry);
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr('Today\'s Work', 'Trabajo de hoy'),
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: Colors.grey[800],
            ),
          ),
          const SizedBox(height: 10),
          ...areaGroups.entries.map((group) {
            final areaName = group.key;
            final sessions = group.value;

            // Aggregate data for this area
            double totalHours = 0;
            bool isActive = false;
            final timeRanges = <String>[];
            final descriptions = <String>[];

            for (final session in sessions) {
              final clockIn = (session['clockIn'] as Timestamp?)?.toDate();
              final clockOut = (session['clockOut'] as Timestamp?)?.toDate();
              final description = session['description'] as String?;
              totalHours += (session['hoursWorked'] ?? 0).toDouble();

              if (clockOut == null) {
                isActive = true;
                timeRanges.add(
                  '${clockIn != null ? _formatTime(clockIn) : '--'} – ${tr('now', 'ahora')}',
                );
              } else {
                timeRanges.add(
                  '${clockIn != null ? _formatTime(clockIn) : '--'} – ${_formatTime(clockOut)}',
                );
              }

              // Skip auto lunch descriptions from the summary
              if (description != null &&
                  description.isNotEmpty &&
                  description != 'Went on lunch break') {
                descriptions.add(AppStrings.workDescription(description));
              }
            }

            return Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.grey[50],
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: Colors.black87,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          isActive ? Icons.play_arrow : Icons.check,
                          color: Colors.white,
                          size: 15,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          areaName,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (isActive)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.green.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            tr('Active', 'Activo'),
                            style: const TextStyle(
                              fontSize: 10,
                              color: Colors.green,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        )
                      else
                        Text(
                          '${totalHours.toStringAsFixed(1)}h',
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            color: Colors.black87,
                            fontSize: 14,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  // All time ranges for this area
                  Text(
                    timeRanges.join(', '),
                    style: TextStyle(fontSize: 12, color: Colors.grey[500]),
                  ),
                  // Combined descriptions
                  if (descriptions.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      descriptions.join(' '),
                      style: TextStyle(fontSize: 12, color: Colors.grey[600]),
                    ),
                  ],
                ],
              ),
            );
          }),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════════
  // END OF DAY PHOTO
  // ═══════════════════════════════════════════════════════════

  // ═══════════════════════════════════════════════════════════
  // DAY SUMMARY (after finishing day)
  // ═══════════════════════════════════════════════════════════

  // ═══════════════════════════════════════════════════════════
  // PAST DAY VIEW — history for any previous day
  // ═══════════════════════════════════════════════════════════

  Widget _buildPastDayView() {
    final dayStart = DateTime(
      _selectedDay.year,
      _selectedDay.month,
      _selectedDay.day,
    );
    final dateLabel = DateFormat(
      'EEEE, MMM d, yyyy',
      AppStrings.dateLocale,
    ).format(_selectedDay);

    return StreamBuilder<QuerySnapshot>(
      stream: _db
          .collection('daily_logs')
          .where('installer_id', isEqualTo: widget.user.id)
          .where('log_date', isEqualTo: Timestamp.fromDate(dayStart))
          .limit(1)
          .snapshots(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(40),
              child: CircularProgressIndicator(color: Colors.black87),
            ),
          );
        }

        final docs = snapshot.data?.docs ?? [];

        if (docs.isEmpty) {
          return Container(
            width: double.infinity,
            padding: const EdgeInsets.all(32),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              children: [
                Text(
                  dateLabel,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 20),
                Icon(Icons.event_busy, size: 56, color: Colors.grey[300]),
                const SizedBox(height: 12),
                Text(
                  tr('No work logged', 'No hay trabajo registrado'),
                  style: TextStyle(
                    fontSize: 16,
                    color: Colors.grey[500],
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  tr(
                    'You didn\'t clock in on this day',
                    'No registraste entrada este día',
                  ),
                  style: TextStyle(fontSize: 13, color: Colors.grey[400]),
                ),
              ],
            ),
          );
        }

        final data = docs.first.data() as Map<String, dynamic>;
        final entries = List<Map<String, dynamic>>.from(
          data['time_entries'] ?? [],
        );

        // Group by area
        final Map<String, List<Map<String, dynamic>>> areaGroups = {};
        for (final entry in entries) {
          final areaName =
              entry['areaName'] as String? ?? tr('Unknown', 'Desconocida');
          areaGroups.putIfAbsent(areaName, () => []).add(entry);
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              dateLabel,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),

            // Area cards (same style as Today's Work)
            ...areaGroups.entries.map((group) {
              final areaName = group.key;
              final sessions = group.value;

              double areaHours = 0;
              double? crewDaysLeftAfter;
              final timeRanges = <String>[];
              final descriptions = <String>[];

              for (final session in sessions) {
                final clockIn = (session['clockIn'] as Timestamp?)?.toDate();
                final clockOut = (session['clockOut'] as Timestamp?)?.toDate();
                final description = session['description'] as String?;
                areaHours += (session['hoursWorked'] ?? 0).toDouble();
                if (session['crewDaysLeftAfter'] != null) {
                  crewDaysLeftAfter = (session['crewDaysLeftAfter'] as num)
                      .toDouble();
                }

                timeRanges.add(
                  '${clockIn != null ? _formatTime(clockIn) : '--'} – ${clockOut != null ? _formatTime(clockOut) : '--'}',
                );

                if (description != null && description.isNotEmpty) {
                  descriptions.add(AppStrings.workDescription(description));
                }
              }

              return Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 26,
                          height: 26,
                          decoration: const BoxDecoration(
                            color: Colors.black87,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            Icons.check,
                            color: Colors.white,
                            size: 15,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            areaName,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Text(
                          '${areaHours.toStringAsFixed(1)}h',
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            color: Colors.black87,
                            fontSize: 15,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      timeRanges.join(', '),
                      style: TextStyle(fontSize: 12, color: Colors.grey[500]),
                    ),
                    if (descriptions.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        descriptions.join(' '),
                        style: TextStyle(fontSize: 13, color: Colors.grey[700]),
                      ),
                    ],
                    if (crewDaysLeftAfter != null) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black87.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          tr(
                            '${crewDaysLeftAfter.toStringAsFixed(1)} crew days to go',
                            'Faltan ${crewDaysLeftAfter.toStringAsFixed(1)} días de cuadrilla',
                          ),
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: Colors.black87,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            }),
          ],
        );
      },
    );
  }

  // ═══════════════════════════════════════════════════════════
  // ACTIONS
  // ═══════════════════════════════════════════════════════════

  Future<void> _clockIn(Map<String, dynamic> area) async {
    setState(() => _isLoading = true);
    try {
      Position? position = await getClockInLocation(context);
      if (position == null) {
        // User cancelled the location dialog — just abort silently
        if (mounted) setState(() => _isLoading = false);
        return;
      }

      await _firestoreService.clockInToArea(
        userId: widget.user.id,
        userName: widget.user.name,
        userRole: widget.user.role,
        areaId: area['id'],
        areaName: area['name'],
        projectId: area['projectId'],
        projectName: area['projectName'],
        levelName: area['levelName'],
        location: GeoPoint(position.latitude, position.longitude),
      );

      setState(() {
        _isClockedIn = true;
        _currentAreaId = area['id'];
        _currentAreaName = area['name'];
        _currentProjectName = area['projectName'];
      });

      _loadAreaInfo(area['id']);
      _loadTodaysState();

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            tr(
              'Clocked in at ${area['name']}',
              'Entrada registrada en ${area['name']}',
            ),
          ),
          backgroundColor: Colors.black87,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _showClockOutDialog() {
    // English values are saved to Firestore; only the display is translated.
    const List<String> descriptionOptions = AppStrings.workItems;

    final Set<int> selected = {};

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(
            tr(
              'Clock out of $_currentAreaName',
              'Registrar salida de $_currentAreaName',
            ),
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  tr('What did you do?', '¿Qué hiciste?'),
                  style: TextStyle(fontSize: 13, color: Colors.grey[600]),
                ),
                const SizedBox(height: 10),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: descriptionOptions.length,
                    itemBuilder: (context, index) {
                      final isSelected = selected.contains(index);
                      return GestureDetector(
                        onTap: () {
                          setDialogState(() {
                            if (isSelected) {
                              selected.remove(index);
                            } else {
                              selected.add(index);
                            }
                          });
                        },
                        child: Container(
                          margin: const EdgeInsets.only(bottom: 6),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: isSelected
                                ? Colors.black87
                                : Colors.grey[100],
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                isSelected
                                    ? Icons.check_circle
                                    : Icons.circle_outlined,
                                size: 20,
                                color: isSelected
                                    ? Colors.white
                                    : Colors.grey[400],
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  AppStrings.workItem(
                                    descriptionOptions[index],
                                  ),
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: isSelected
                                        ? Colors.white
                                        : Colors.black87,
                                    fontWeight: isSelected
                                        ? FontWeight.w600
                                        : FontWeight.normal,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(AppStrings.cancel),
            ),
            ElevatedButton(
              onPressed: () {
                if (selected.isEmpty) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        tr(
                          'Please select what you did',
                          'Selecciona lo que hiciste',
                        ),
                      ),
                      backgroundColor: Colors.orange,
                    ),
                  );
                  return;
                }

                final sortedSelection = selected.toList()..sort();
                final description = sortedSelection
                    .map((i) => descriptionOptions[i])
                    .join(', ');

                final messenger = ScaffoldMessenger.of(context);

                Navigator.pop(dialogContext);

                // Location is best effort here: an off-site clock-out is
                // flagged for the supervisor, never blocked.
                getLocationQuietly()
                    .then(
                      (location) => _firestoreService.clockOutOfArea(
                        userId: widget.user.id,
                        description: description,
                        location: location,
                      ),
                    )
                    .then((_) {
                      if (!mounted) return;
                      setState(() {
                        _isClockedIn = false;
                        _currentAreaId = null;
                        _currentAreaName = null;
                        _currentProjectName = null;
                      });
                      _loadTodaysState();
                      messenger.showSnackBar(
                        SnackBar(
                          content: Text(tr('Clocked out', 'Salida registrada')),
                          backgroundColor: Colors.black87,
                        ),
                      );
                    });
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.black87,
                foregroundColor: Colors.white,
              ),
              child: Text(tr('Clock Out', 'Registrar Salida')),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _finishDay() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('Finish the day?', '¿Terminar el día?')),
        content: Text(
          tr(
            "This wraps up your day — you won't be able to clock back in until tomorrow.",
            'Esto cierra tu día — no podrás registrar entrada de nuevo hasta mañana.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('Cancel', 'Cancelar')),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.black87),
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              tr('Finish Day', 'Terminar el Día'),
              style: const TextStyle(color: Colors.white),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    await _firestoreService.completeDayLog(userId: widget.user.id);
    NotificationService.cancelClockOutReminder();
    setState(() => _isDayComplete = true);

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          tr('Day complete! Great work.', '¡Día terminado! Buen trabajo.'),
        ),
        backgroundColor: Colors.black87,
      ),
    );
  }

  /// Undo an accidental Finish Day — reopens today's log.
  Future<void> _resumeDay() async {
    await _firestoreService.reopenDayLog(userId: widget.user.id);
    setState(() => _isDayComplete = false);

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          tr(
            'Day resumed — you can clock in again.',
            'Día reanudado — puedes registrar entrada de nuevo.',
          ),
        ),
        backgroundColor: Colors.black87,
      ),
    );
  }

  /// Start lunch while clocked in at an area.
  /// This is a PAUSE — the time entry stays open, lunch time is
  /// subtracted from hours when they eventually clock out.
  Future<void> _startLunchFromArea() async {
    await _firestoreService.startLunch(userId: widget.user.id);

    setState(() {
      _isOnLunch = true;
      _lunchStartTime = DateTime.now();
      // NOTE: stays clocked in — lunch is just a pause
    });

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          tr(
            'Lunch started at ${_formatTime(_lunchStartTime!)}',
            'Almuerzo iniciado a las ${_formatTime(_lunchStartTime!)}',
          ),
        ),
        backgroundColor: Colors.orange,
      ),
    );
  }

  Future<void> _endLunch() async {
    await _firestoreService.endLunch(userId: widget.user.id);

    setState(() {
      _isOnLunch = false;
      _hasHadLunch = true;
      _lunchStartTime = null;
    });

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          tr(
            'Back to work at ${_currentAreaName ?? "your area"}',
            'De vuelta al trabajo en ${_currentAreaName ?? "tu área"}',
          ),
        ),
        backgroundColor: Colors.blue,
      ),
    );
  }

  /// Returns null if permission denied (caller handles gracefully).
  Future<void> _logout() async {
    final navigator = Navigator.of(context);
    await _authService.signOut();
    navigator.pushReplacement(
      MaterialPageRoute(builder: (_) => const LoginScreen()),
    );
  }

  void _showProfileSheet() {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Handle bar
                Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey[300],
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 20),
                // Avatar + Name + Role
                CircleAvatar(
                  radius: 32,
                  backgroundColor: Colors.black87.withValues(alpha: 0.1),
                  child: Text(
                    _getInitials(widget.user.name),
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                      color: Colors.black87,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  widget.user.name,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _formatRole(widget.user.role),
                  style: TextStyle(fontSize: 14, color: Colors.grey[600]),
                ),
                const SizedBox(height: 20),
                // Language toggle
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      AppStrings.toggleLocale();
                      Navigator.pop(sheetContext);
                      setState(() {}); // Refresh UI with new language
                    },
                    icon: const Icon(Icons.language, size: 18),
                    label: Text(AppStrings.isSpanish ? 'English' : 'Español'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.black87,
                      side: BorderSide(color: Colors.grey[300]!),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                // Sign Out
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      _logout();
                    },
                    icon: const Icon(Icons.logout, size: 18),
                    label: Text(AppStrings.signOut),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.black87,
                      side: const BorderSide(color: Colors.black54),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                // Delete Account
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(sheetContext);
                      _confirmDeleteAccount();
                    },
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: Text(AppStrings.deleteAccount),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.red,
                      side: const BorderSide(color: Colors.red),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  String _getInitials(String name) {
    final parts = name.trim().split(RegExp(r'\s+'));
    if (parts.length >= 2) {
      return '${parts[0][0]}${parts[1][0]}'.toUpperCase();
    }
    return name.isNotEmpty ? name[0].toUpperCase() : '?';
  }

  String _formatRole(String role) => AppStrings.role(role);

  Future<void> _confirmDeleteAccount() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(AppStrings.deleteAccountConfirmTitle),
        content: Text(AppStrings.deleteAccountConfirmBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(AppStrings.cancel),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red,
              foregroundColor: Colors.white,
            ),
            child: Text(AppStrings.delete),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      setState(() => _isLoading = true);
      final result = await _authService.deleteAccount(widget.user.id);
      if (!mounted) return;
      setState(() => _isLoading = false);

      if (result['success'] == true) {
        Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const LoginScreen()),
          (route) => false,
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              result['message'] ??
                  tr(
                    'Failed to delete account',
                    'No se pudo eliminar la cuenta',
                  ),
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  // ═══════════════════════════════════════════════════════════
  // SHARED WIDGETS
  // ═══════════════════════════════════════════════════════════

  Widget _buildPillButton({
    required String label,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Center(
      child: FractionallySizedBox(
        widthFactor: 0.85,
        child: GestureDetector(
          onTap: _isLoading ? null : onTap,
          child: Container(
            height: 52,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(26),
              boxShadow: [
                BoxShadow(
                  color: color.withValues(alpha: 0.35),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: _isLoading
                ? const Center(
                    child: CircularProgressIndicator(
                      color: Colors.white,
                      strokeWidth: 3,
                    ),
                  )
                : Center(
                    child: Text(
                      label,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  String _formatTime(DateTime time) {
    final hour = time.hour > 12
        ? time.hour - 12
        : (time.hour == 0 ? 12 : time.hour);
    final period = time.hour >= 12 ? 'PM' : 'AM';
    final minute = time.minute.toString().padLeft(2, '0');
    return '$hour:$minute $period';
  }
}
