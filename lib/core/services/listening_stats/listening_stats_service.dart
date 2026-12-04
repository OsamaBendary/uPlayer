import 'dart:convert';

import 'package:on_audio_query/on_audio_query.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:u_player/core/services/play_count/play_count_service.dart';

/// Persists actual listening time (milliseconds) per song.
///
/// Two sources feed the totals:
/// * [legacyMs] — a one-time estimate seeded from the pre-existing play counts
///   (`playCount × duration`) so upgrading users keep their history.
/// * [realMs] — time actually listened since this version was installed,
///   accumulated from playback position deltas (seeks are ignored).
///
/// Daily buckets in [dailyMs] power the "This year" Wrapped view. All-time
/// totals combine legacy + real time; the yearly view uses only dated buckets.
class ListeningStatsService {
  ListeningStatsService._();
  static final ListeningStatsService instance = ListeningStatsService._();

  static const String _realKey = 'song_listened_ms_v1';
  static const String _legacyKey = 'song_legacy_listened_ms_v1';
  static const String _dailyKey = 'song_daily_listened_ms_v1';
  static const String _seededKey = 'song_legacy_listened_seeded_v1';

  final Map<String, int> _real = {};
  final Map<String, int> _legacy = {};
  final Map<String, int> _daily = {};

  bool _loaded = false;
  bool _dirty = false;
  Future<void>? _flushFuture;

  bool get isLoaded => _loaded;

  Map<String, int> get legacyMs => Map.unmodifiable(_legacy);
  Map<String, int> get realMs => Map.unmodifiable(_real);
  Map<String, int> get dailyMs => Map.unmodifiable(_daily);

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    final prefs = await SharedPreferences.getInstance();
    _readMapInto(_real, prefs.getString(_realKey));
    _readMapInto(_legacy, prefs.getString(_legacyKey));
    _readMapInto(_daily, prefs.getString(_dailyKey));
    _loaded = true;
  }

  /// Seeds the legacy estimate exactly once. Call during playback init before
  /// any real listening is recorded so new plays are not double-counted.
  Future<void> seedLegacyIfNeeded(List<SongModel> songs) async {
    await ensureLoaded();
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_seededKey) == true) return;

    final counts = await PlayCountService().getAllPlayCounts();
    for (final song in songs) {
      final count = counts[song.id.toString()] ?? 0;
      final duration = song.duration ?? 0;
      if (count > 0 && duration > 0) {
        _legacy[song.id.toString()] = count * duration;
      }
    }
    await prefs.setBool(_seededKey, true);
    _dirty = true;
    await flush();
  }

  /// Adds [ms] of real listening to [songId]. Cheap and synchronous; callers
  /// flush periodically rather than writing prefs on every position tick.
  void recordListened(int songId, int ms, {DateTime? at}) {
    if (!_loaded || ms <= 0) return;
    final key = songId.toString();
    _real[key] = (_real[key] ?? 0) + ms;

    final when = at ?? DateTime.now();
    final dayKey = '$key|${when.year.toString().padLeft(4, '0')}-'
        '${when.month.toString().padLeft(2, '0')}-'
        '${when.day.toString().padLeft(2, '0')}';
    _daily[dayKey] = (_daily[dayKey] ?? 0) + ms;
    _dirty = true;
  }

  Future<void> flush() {
    if (!_dirty) return Future.value();
    final inFlight = _flushFuture;
    if (inFlight != null) return inFlight;
    _flushFuture = _flushDirty().whenComplete(() => _flushFuture = null);
    return _flushFuture!;
  }

  Future<void> _flushDirty() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_realKey, jsonEncode(_real));
    await prefs.setString(_legacyKey, jsonEncode(_legacy));
    await prefs.setString(_dailyKey, jsonEncode(_daily));
    _dirty = false;
  }

  /// All-time listened milliseconds for a song (legacy estimate + real time).
  int totalMsForSong(int songId) {
    final key = songId.toString();
    return (_legacy[key] ?? 0) + (_real[key] ?? 0);
  }

  int get totalMsAllTime {
    var total = 0;
    for (final value in _legacy.values) {
      total += value;
    }
    for (final value in _real.values) {
      total += value;
    }
    return total;
  }

  int totalMsForYear(int year) {
    final prefix = '$year-';
    var total = 0;
    _daily.forEach((key, value) {
      final separator = key.indexOf('|');
      if (separator == -1) return;
      if (key.substring(separator + 1).startsWith(prefix)) {
        total += value;
      }
    });
    return total;
  }

  /// Per-song listening time for one calendar year, from daily buckets only.
  Map<int, int> perSongMsForYear(int year) {
    final prefix = '$year-';
    final result = <int, int>{};
    _daily.forEach((key, value) {
      final separator = key.indexOf('|');
      if (separator == -1) return;
      if (!key.substring(separator + 1).startsWith(prefix)) return;
      final songId = int.tryParse(key.substring(0, separator));
      if (songId == null) return;
      result[songId] = (result[songId] ?? 0) + value;
    });
    return result;
  }

  /// Total listened milliseconds per calendar day for [year].
  Map<DateTime, int> perDayMsForYear(int year) {
    final prefix = '$year-';
    final result = <DateTime, int>{};
    _daily.forEach((key, value) {
      final separator = key.indexOf('|');
      if (separator == -1) return;
      final day = key.substring(separator + 1);
      if (!day.startsWith(prefix)) return;
      final parts = day.split('-');
      if (parts.length != 3) return;
      final parsed = DateTime.tryParse(
        '${parts[0]}-${parts[1].padLeft(2, '0')}-${parts[2].padLeft(2, '0')}',
      );
      if (parsed == null) return;
      result[parsed] = (result[parsed] ?? 0) + value;
    });
    return result;
  }

  Future<void> clearAll() async {
    _real.clear();
    _legacy.clear();
    _daily.clear();
    _dirty = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_realKey);
    await prefs.remove(_legacyKey);
    await prefs.remove(_dailyKey);
    // Keep the seed marker set so clearing stats does not immediately
    // re-estimate from the (also cleared) play counts.
    await prefs.setBool(_seededKey, true);
  }

  static void _readMapInto(Map<String, int> target, String? raw) {
    target.clear();
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      decoded.forEach((key, value) {
        if (value is num) target[key] = value.toInt();
      });
    } catch (_) {
      // Corrupted stats should never crash the app.
    }
  }
}
