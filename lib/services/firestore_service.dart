import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:geolocator/geolocator.dart';

class FirestoreService {
  final FirebaseFirestore _db = FirebaseFirestore.instance;

  // Collections
  CollectionReference get projects => _db.collection('projects');
  CollectionReference get users => _db.collection('users');
  CollectionReference get dailyLogs => _db.collection('daily_logs');
  CollectionReference get crews => _db.collection('crews');

  /// How long clock in/out actions wait for the server before moving on.
  static const _serverWait = Duration(seconds: 3);

  /// Waits for a write to reach the server, but no longer than [_serverWait].
  ///
  /// Firestore saves every write on the device immediately and sends it
  /// when the connection returns, but the write's Future only completes
  /// once the server confirms. Offline that never happens, so awaiting it
  /// directly would leave clock in/out spinning forever.
  Future<void> _queuedWrite(Future<void> write) async {
    try {
      await write.timeout(_serverWait);
    } on TimeoutException {
      // Offline or slow: saved locally, will sync automatically.
    }
  }

  // ─── PROJECTS / JOB SITES ────────────────────────────────

  Future<void> addProject({
    required String name,
    required String location,
  }) async {
    await projects.add({
      'name': name,
      'location': location,
      'status': 'active',
      'created_at': FieldValue.serverTimestamp(),
    });
  }

  Stream<QuerySnapshot> getProjects() {
    return projects.orderBy('created_at', descending: true).snapshots();
  }

  Future<void> updateProject({
    required String projectId,
    required String name,
    required String location,
  }) async {
    await projects.doc(projectId).update({'name': name, 'location': location});
  }

  Future<void> updateProjectStatus({
    required String projectId,
    required String status,
  }) async {
    await projects.doc(projectId).update({'status': status});
  }

  // ─── AREAS (within job sites) ─────────────────────────────

  Future<String> addArea({
    required String projectId,
    required String projectName,
    required String levelName,
    required String areaName,
    required double totalCrewDays,
  }) async {
    final doc = await _db.collection('areas').add({
      'projectId': projectId,
      'projectName': projectName,
      'levelName': levelName,
      'name': areaName,
      'totalCrewDays': totalCrewDays,
      'consumedCrewDays': 0.0,
      'assignedPeople': <String>[],
      'status': 'active',
      'createdAt': FieldValue.serverTimestamp(),
    });
    return doc.id;
  }

  Stream<QuerySnapshot> getAreasForProject(String projectId) {
    return _db
        .collection('areas')
        .where('projectId', isEqualTo: projectId)
        .snapshots();
  }

  Future<void> updateArea({
    required String areaId,
    required String name,
    required double totalCrewDays,
  }) async {
    await _db.collection('areas').doc(areaId).update({
      'name': name,
      'totalCrewDays': totalCrewDays,
    });
  }

  /// Delete an area. Historical daily_logs entries referencing it
  /// are preserved — only the area document itself is removed.
  Future<void> deleteArea(String areaId) async {
    await _db.collection('areas').doc(areaId).delete();
  }

  /// Assign a worker to a job site's pool.
  Future<void> assignWorkerToProject({
    required String projectId,
    required String workerId,
  }) async {
    await _db.collection('projects').doc(projectId).update({
      'assignedWorkers': FieldValue.arrayUnion([workerId]),
    });
  }

  /// Remove a worker from a job site's pool.
  Future<void> removeWorkerFromProject({
    required String projectId,
    required String workerId,
  }) async {
    await _db.collection('projects').doc(projectId).update({
      'assignedWorkers': FieldValue.arrayRemove([workerId]),
    });
  }

  /// Assign a foreman to a project.
  Future<void> assignForemanToProject({
    required String projectId,
    required String foremanId,
  }) async {
    await _db.collection('projects').doc(projectId).update({
      'assignedForemen': FieldValue.arrayUnion([foremanId]),
    });
  }

  /// Remove a foreman from a project.
  Future<void> removeForemanFromProject({
    required String projectId,
    required String foremanId,
  }) async {
    await _db.collection('projects').doc(projectId).update({
      'assignedForemen': FieldValue.arrayRemove([foremanId]),
    });
  }

  Future<void> assignPeopleToArea({
    required String areaId,
    required List<String> peopleIds,
  }) async {
    await _db.collection('areas').doc(areaId).update({
      'assignedPeople': peopleIds,
    });
  }

  /// Assign a person to an area. Automatically removes them from any
  /// other area they were assigned to (one person = one area at a time).
  /// Historical time entries are never touched.
  Future<void> addPersonToArea({
    required String areaId,
    required String userId,
  }) async {
    // Remove from all other areas first
    final currentAssignments = await _db
        .collection('areas')
        .where('assignedPeople', arrayContains: userId)
        .get();

    for (final doc in currentAssignments.docs) {
      if (doc.id != areaId) {
        await doc.reference.update({
          'assignedPeople': FieldValue.arrayRemove([userId]),
        });
      }
    }

    // Add to the new area
    await _db.collection('areas').doc(areaId).update({
      'assignedPeople': FieldValue.arrayUnion([userId]),
    });
  }

  Future<void> removePersonFromArea({
    required String areaId,
    required String userId,
  }) async {
    await _db.collection('areas').doc(areaId).update({
      'assignedPeople': FieldValue.arrayRemove([userId]),
    });
  }

  // ─── SITE LOCATION (geofence) ──────────────────────────────

  /// Radius around a site's pin that counts as "on site" when none is set.
  static const double defaultSiteRadiusFt = 500;

  /// Pin a job site's location — from a phone standing on site, or admin.
  Future<void> setProjectLocation({
    required String projectId,
    required GeoPoint location,
    required String setBy,
    double? radiusFt,
  }) async {
    await _db.collection('projects').doc(projectId).update({
      'siteLocation': location,
      'siteLocationSetBy': setBy,
      'siteLocationSetAt': FieldValue.serverTimestamp(),
      'siteRadiusFt': ?radiusFt,
    });
  }

  /// Distance from [here] to the site's pin and whether that is outside the
  /// site radius, as entry fields `<prefix>DistanceFt` / `<prefix>OffSite`.
  /// Empty when the site has no pin, or it can't be read (e.g. offline with
  /// nothing cached) — a clock-in is never blocked by this check.
  Future<Map<String, dynamic>> _siteCheck(
    String? projectId,
    GeoPoint here,
    String prefix,
  ) async {
    if (projectId == null) return {};
    try {
      final doc = await _db
          .collection('projects')
          .doc(projectId)
          .get()
          .timeout(const Duration(seconds: 5));
      final data = doc.data();
      final pin = data?['siteLocation'] as GeoPoint?;
      if (pin == null) return {};
      final radius = (data?['siteRadiusFt'] ?? defaultSiteRadiusFt).toDouble();
      final feet = distanceFeet(here, pin);
      return {
        '${prefix}DistanceFt': feet.roundToDouble(),
        '${prefix}OffSite': feet > radius,
      };
    } catch (_) {
      return {};
    }
  }

  // ─── SITE HOURS (standing start/end of the work day) ──────

  /// Set a job site's standing daily hours ('HH:mm' 24h strings). They apply
  /// every day until changed. Reminders are based on them: clock-in nudge at
  /// start + 15 min, clock-out nudge at end + 30 min.
  Future<void> setProjectHours({
    required String projectId,
    required String workStart,
    required String workEnd,
    required String setBy,
  }) async {
    await _db.collection('projects').doc(projectId).update({
      'workStart': workStart,
      'workEnd': workEnd,
      'hoursSetBy': setBy,
      'hoursSetAt': FieldValue.serverTimestamp(),
    });
  }

  /// A site's standing hours, or nulls when not set (or unreadable offline).
  Future<({String? start, String? end})> getProjectWorkHours(
    String projectId,
  ) async {
    try {
      final doc = await _db
          .collection('projects')
          .doc(projectId)
          .get()
          .timeout(const Duration(seconds: 5));
      return (
        start: doc.data()?['workStart'] as String?,
        end: doc.data()?['workEnd'] as String?,
      );
    } catch (_) {
      return (start: null, end: null);
    }
  }

  /// The site an installer would clock into today: their assigned area's
  /// project. Null when they have no active area.
  Future<String?> assignedProjectIdFor(String userId) async {
    try {
      final snapshot = await _db
          .collection('areas')
          .where('assignedPeople', arrayContains: userId)
          .where('status', isEqualTo: 'active')
          .limit(1)
          .get()
          .timeout(const Duration(seconds: 5));
      if (snapshot.docs.isEmpty) return null;
      return snapshot.docs.first.data()['projectId'] as String?;
    } catch (_) {
      return null;
    }
  }

  /// The active area on [projectId] that [userId] is assigned to, or null.
  /// Queried by assignment (same index the installer's area list uses),
  /// then matched to the site — a person holds one area at a time anyway.
  Future<Map<String, dynamic>?> assignedAreaOn(
    String projectId,
    String userId,
  ) async {
    try {
      final snapshot = await _db
          .collection('areas')
          .where('assignedPeople', arrayContains: userId)
          .where('status', isEqualTo: 'active')
          .get()
          .timeout(const Duration(seconds: 5));
      for (final doc in snapshot.docs) {
        if (doc.data()['projectId'] == projectId) {
          return {'id': doc.id, ...doc.data()};
        }
      }
    } catch (_) {
      // Offline or unreadable: clock in at site level as before.
    }
    return null;
  }

  // ─── DAILY LOGS (area-based time tracking) ────────────────

  /// Clock in at a specific area. Creates or updates today's daily log.
  ///
  /// Foremen clock in at a whole job site: [areaId] and [areaName] are null,
  /// and their hours are not counted against any area's crew days.
  Future<void> clockInToArea({
    required String userId,
    required String userName,
    required String userRole,
    required String projectId,
    required String projectName,
    required GeoPoint location,
    String? areaId,
    String? areaName,
    String? levelName,
  }) async {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);

    // Check if there's already a daily log for today
    final existing = await dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .limit(1)
        .get();

    final timeEntry = {
      'areaId': areaId,
      'areaName': areaName,
      'projectId': projectId,
      'projectName': projectName,
      'levelName': areaId == null ? null : (levelName ?? 'Unassigned'),
      'clockIn': Timestamp.now(),
      'clockOut': null,
      'description': null,
      'hoursWorked': 0,
      'clockInLocation': location,
      ...await _siteCheck(projectId, location, 'clockIn'),
    };

    if (existing.docs.isEmpty) {
      // Create new daily log
      // doc().set() rather than add(): add() waits for the server.
      await _queuedWrite(
        dailyLogs.doc().set({
          'installer_id': userId,
          'installer_name': userName,
          'installer_role': userRole,
          'log_date': Timestamp.fromDate(todayStart),
          'date': FieldValue.serverTimestamp(),
          'location': location,
          'time_entries': [timeEntry],
          'photo_url': null,
          'is_day_complete': false,
        }),
      );
    } else {
      // Add new time entry to existing log
      await _queuedWrite(
        existing.docs.first.reference.update({
          'time_entries': FieldValue.arrayUnion([timeEntry]),
        }),
      );
    }
  }

  /// Clock out of current area. Updates the last time entry.
  /// Hours worked exclude any lunch break taken during this session.
  Future<void> clockOutOfArea({
    required String userId,
    required String description,
    GeoPoint? location,
  }) async {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);

    final snapshot = await dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .limit(1)
        .get();

    if (snapshot.docs.isEmpty) return;
    await _closeOpenEntry(
      snapshot.docs.first,
      userId: userId,
      description: description,
      clockOut: now,
      location: location,
    );
  }

  /// Clock out a session the user forgot to close, at the time they say
  /// they left. Works for today's log or an earlier day's.
  Future<void> clockOutMissed({
    required String logId,
    required String userId,
    required DateTime leftAt,
  }) async {
    final doc = await dailyLogs.doc(logId).get();
    if (!doc.exists) return;
    await _closeOpenEntry(
      doc,
      userId: userId,
      description: missedClockOutDescription,
      clockOut: leftAt,
      missed: true,
    );
  }

  /// Stored description for a session closed through the missed clock-out
  /// dialog (English, like all stored descriptions).
  static const missedClockOutDescription = 'Forgot to clock out';

  /// Daily logs from the last [days] days (today included) whose last
  /// time entry was never clocked out, oldest first.
  Future<List<Map<String, dynamic>>> getLogsWithOpenEntry(
    String userId, {
    int days = 14,
  }) async {
    final now = DateTime.now();
    final cutoff = DateTime(now.year, now.month, now.day - days);

    // Two equality filters: served by single-field indexes, no composite
    // index needed. Date filtering happens below.
    final snapshot = await dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('is_day_complete', isEqualTo: false)
        .get();

    final open = <Map<String, dynamic>>[];
    for (final doc in snapshot.docs) {
      final data = doc.data() as Map<String, dynamic>;
      final logDate = (data['log_date'] as Timestamp?)?.toDate();
      if (logDate == null || logDate.isBefore(cutoff)) continue;
      final entries = List<Map<String, dynamic>>.from(
        data['time_entries'] ?? [],
      );
      if (entries.isNotEmpty && entries.last['clockOut'] == null) {
        open.add({'id': doc.id, ...data});
      }
    }
    open.sort(
      (a, b) =>
          (a['log_date'] as Timestamp).compareTo(b['log_date'] as Timestamp),
    );
    return open;
  }

  /// Closes the open (last) time entry of [doc] at [clockOut].
  /// Hours worked exclude any lunch break taken during the session; a lunch
  /// that was never ended is treated as lasting until [clockOut].
  Future<void> _closeOpenEntry(
    DocumentSnapshot doc, {
    required String userId,
    required String description,
    required DateTime clockOut,
    bool missed = false,
    GeoPoint? location,
  }) async {
    final data = doc.data() as Map<String, dynamic>;
    final entries = List<Map<String, dynamic>>.from(data['time_entries'] ?? []);

    if (entries.isEmpty) return;

    // Find the last entry (the one without a clockOut)
    final lastIndex = entries.length - 1;
    final lastEntry = entries[lastIndex];
    if (lastEntry['clockOut'] != null) return;

    // Calculate hours worked (lunch taken during THIS session is excluded)
    final clockIn = (lastEntry['clockIn'] as Timestamp?)?.toDate() ?? clockOut;
    final isOnLunch = data['is_on_lunch'] == true;
    final hoursWorked = sessionHoursWorked(
      clockIn: clockIn,
      clockOut: clockOut,
      lunchStart: (data['lunch_start'] as Timestamp?)?.toDate(),
      lunchEnd: (data['lunch_end'] as Timestamp?)?.toDate(),
      isOnLunch: isOnLunch,
    );

    // Update crew days consumed for this area, then snapshot the
    // remaining count into the entry so history can show the countdown.
    // Foremen clock in at a whole site (no area), so nothing is consumed.
    final areaId = lastEntry['areaId'] as String?;
    double? crewDaysLeftSnapshot;
    if (areaId != null) {
      await _updateCrewDaysConsumed(areaId, userId, hoursWorked);

      // Read back the area's new state for the snapshot
      final areaDoc = await _db.collection('areas').doc(areaId).get();
      if (areaDoc.exists) {
        final areaData = areaDoc.data() as Map<String, dynamic>;
        final total = (areaData['totalCrewDays'] ?? 0).toDouble();
        final consumed = (areaData['consumedCrewDays'] ?? 0).toDouble();
        final peopleCount = (areaData['assignedPeople'] as List?)?.length ?? 0;
        final pairs = peopleCount / 2;
        final remaining = total - consumed;
        crewDaysLeftSnapshot = pairs > 0 ? remaining / pairs : remaining;
      }
    }

    // Where they were when they clocked out (missed clock-outs have none)
    final siteCheck = location == null
        ? const <String, dynamic>{}
        : await _siteCheck(
            lastEntry['projectId'] as String?,
            location,
            'clockOut',
          );

    // Update the entry (with snapshot if available)
    entries[lastIndex] = {
      ...lastEntry,
      'clockOut': Timestamp.fromDate(clockOut),
      'description': description,
      'hoursWorked': double.parse(hoursWorked.toStringAsFixed(2)),
      if (missed) 'clockOutMissed': true,
      'clockOutLocation': ?location,
      ...siteCheck,
      if (crewDaysLeftSnapshot != null)
        'crewDaysLeftAfter': double.parse(
          crewDaysLeftSnapshot.toStringAsFixed(1),
        ),
    };

    await _queuedWrite(
      doc.reference.update({
        'time_entries': entries,
        if (isOnLunch) 'is_on_lunch': false,
        if (isOnLunch) 'lunch_end': Timestamp.fromDate(clockOut),
      }),
    );
  }

  /// Update crew days consumed based on hours worked.
  /// Formula: crew days consumed = (people × hours) / 16
  /// Per person: hours / 16
  Future<void> _updateCrewDaysConsumed(
    String areaId,
    String userId,
    double hoursWorked,
  ) async {
    // Each person contributes hours/16 crew days
    final crewDaysContributed = hoursWorked / 16.0;

    await _queuedWrite(
      _db.collection('areas').doc(areaId).update({
        'consumedCrewDays': FieldValue.increment(crewDaysContributed),
      }),
    );
  }

  /// Save end-of-day photo.
  Future<void> saveDayPhoto({
    required String userId,
    required String photoUrl,
  }) async {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);

    final snapshot = await dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .limit(1)
        .get();

    if (snapshot.docs.isNotEmpty) {
      await snapshot.docs.first.reference.update({'photo_url': photoUrl});
    }
  }

  /// Start lunch. A pause: the open time entry stays open, and the lunch
  /// time is subtracted from hours when the user clocks out.
  Future<void> startLunch({required String userId}) => _updateTodaysLog(
    userId,
    {'is_on_lunch': true, 'lunch_start': Timestamp.now()},
  );

  Future<void> endLunch({required String userId}) => _updateTodaysLog(userId, {
    'is_on_lunch': false,
    'lunch_end': Timestamp.now(),
  });

  Future<void> _updateTodaysLog(
    String userId,
    Map<String, dynamic> data,
  ) async {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);

    final snapshot = await dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .limit(1)
        .get();

    if (snapshot.docs.isNotEmpty) {
      await _queuedWrite(snapshot.docs.first.reference.update(data));
    }
  }

  /// Mark day as complete (final clock out).
  Future<void> completeDayLog({required String userId}) async {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);

    final snapshot = await dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .limit(1)
        .get();

    if (snapshot.docs.isNotEmpty) {
      await _queuedWrite(
        snapshot.docs.first.reference.update({'is_day_complete': true}),
      );
    }
  }

  /// Reopen a day that was finished by mistake.
  Future<void> reopenDayLog({required String userId}) async {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);

    final snapshot = await dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .limit(1)
        .get();

    if (snapshot.docs.isNotEmpty) {
      await _queuedWrite(
        snapshot.docs.first.reference.update({'is_day_complete': false}),
      );
    }
  }

  /// Get today's log for a user.
  Future<Map<String, dynamic>?> getTodaysLog(String userId) async {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);

    final snapshot = await dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .limit(1)
        .get();

    if (snapshot.docs.isEmpty) return null;
    return {
      'id': snapshot.docs.first.id,
      ...snapshot.docs.first.data() as Map<String, dynamic>,
    };
  }

  /// Stream today's log for live updates.
  Stream<QuerySnapshot> streamTodaysLog(String userId) {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);

    return dailyLogs
        .where('installer_id', isEqualTo: userId)
        .where('log_date', isEqualTo: Timestamp.fromDate(todayStart))
        .limit(1)
        .snapshots();
  }

  /// Get the user's currently assigned area.
  Future<Map<String, dynamic>?> getAssignedArea(String userId) async {
    final snapshot = await _db
        .collection('areas')
        .where('assignedPeople', arrayContains: userId)
        .where('status', isEqualTo: 'active')
        .limit(1)
        .get();

    if (snapshot.docs.isEmpty) return null;
    return {'id': snapshot.docs.first.id, ...snapshot.docs.first.data()};
  }

  /// Get all areas assigned to a user.
  Future<List<Map<String, dynamic>>> getAssignedAreas(String userId) async {
    final snapshot = await _db
        .collection('areas')
        .where('assignedPeople', arrayContains: userId)
        .where('status', isEqualTo: 'active')
        .get();

    return snapshot.docs.map((doc) => {'id': doc.id, ...doc.data()}).toList();
  }
}

/// Hours worked for one area session, [clockIn] to [clockOut], minus a lunch
/// break that fell inside that window. A lunch still open at clock-out
/// ([isOnLunch]) is treated as ending at [clockOut]. Never negative.
///
/// Kept as a plain function (no Firestore) so payroll math can be unit tested.
double sessionHoursWorked({
  required DateTime clockIn,
  required DateTime clockOut,
  DateTime? lunchStart,
  DateTime? lunchEnd,
  bool isOnLunch = false,
}) {
  double hours = clockOut.difference(clockIn).inMinutes / 60.0;

  final end = isOnLunch ? clockOut : lunchEnd;
  if (lunchStart != null && end != null) {
    // Lunch happened within this session's window?
    if (lunchStart.isAfter(clockIn) && !end.isAfter(clockOut)) {
      hours -= end.difference(lunchStart).inMinutes / 60.0;
    }
  }
  return hours < 0 ? 0 : hours;
}

/// Straight-line distance in feet between two points.
double distanceFeet(GeoPoint a, GeoPoint b) =>
    Geolocator.distanceBetween(
      a.latitude,
      a.longitude,
      b.latitude,
      b.longitude,
    ) *
    3.28084;

/// "350 ft" under a quarter mile, otherwise "1.8 mi".
String formatDistanceFt(num? feet) {
  final f = (feet ?? 0).toDouble();
  return f < 1320 ? '${f.round()} ft' : '${(f / 5280).toStringAsFixed(1)} mi';
}

/// Parses 'HH:mm' into today's-or-[day]'s DateTime, or null if malformed.
DateTime? timeOnDay(String? hhmm, DateTime day) {
  if (hhmm == null) return null;
  final parts = hhmm.split(':');
  if (parts.length != 2) return null;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  if (h == null || m == null || h > 23 || m > 59) return null;
  return DateTime(day.year, day.month, day.day, h, m);
}
