import 'dart:convert';

import 'package:on_audio_query/on_audio_query.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A single album tracked as downloaded through uPlayer.
class DownloadedAlbum {
  final String album;
  final String artist;
  final String? coverUrl;
  final int totalTracks;
  final int downloadedTracks;
  final int lastUpdatedMs;

  const DownloadedAlbum({
    required this.album,
    required this.artist,
    required this.totalTracks,
    required this.downloadedTracks,
    required this.lastUpdatedMs,
    this.coverUrl,
  });

  String get key => '$album\u0000$artist';

  double get progress => totalTracks <= 0
      ? 0
      : (downloadedTracks / totalTracks).clamp(0.0, 1.0).toDouble();

  bool get isComplete => totalTracks > 0 && downloadedTracks >= totalTracks;

  DownloadedAlbum copyWith({
    String? coverUrl,
    int? totalTracks,
    int? downloadedTracks,
    int? lastUpdatedMs,
  }) {
    return DownloadedAlbum(
      album: album,
      artist: artist,
      coverUrl: coverUrl ?? this.coverUrl,
      totalTracks: totalTracks ?? this.totalTracks,
      downloadedTracks: downloadedTracks ?? this.downloadedTracks,
      lastUpdatedMs: lastUpdatedMs ?? this.lastUpdatedMs,
    );
  }

  Map<String, dynamic> toJson() => {
        'album': album,
        'artist': artist,
        'coverUrl': coverUrl,
        'totalTracks': totalTracks,
        'downloadedTracks': downloadedTracks,
        'lastUpdatedMs': lastUpdatedMs,
      };

  static DownloadedAlbum? fromJson(Map<String, dynamic> json) {
    final album = json['album'] as String?;
    final artist = json['artist'] as String?;
    if (album == null || album.isEmpty) return null;
    return DownloadedAlbum(
      album: album,
      artist: artist == null || artist.isEmpty ? 'Unknown Artist' : artist,
      coverUrl: json['coverUrl'] as String?,
      totalTracks: (json['totalTracks'] as num?)?.toInt() ?? 0,
      downloadedTracks: (json['downloadedTracks'] as num?)?.toInt() ?? 0,
      lastUpdatedMs: (json['lastUpdatedMs'] as num?)?.toInt() ??
          DateTime.now().millisecondsSinceEpoch,
    );
  }
}

/// Persists which albums have been downloaded through the app, independent of
/// the device media library. The library scan can lag behind a fresh download
/// (or miss files the user moved), so this registry lets the Download tab show
/// an accurate, trackable "downloaded albums" history.
class DownloadedAlbumsService {
  DownloadedAlbumsService._();
  static final DownloadedAlbumsService instance = DownloadedAlbumsService._();

  static const String _key = 'downloaded_albums_v1';
  static const String _seededKey = 'downloaded_albums_seeded_v1';

  final List<DownloadedAlbum> _albums = [];
  bool _loaded = false;

  List<DownloadedAlbum> get albums {
    final sorted = List<DownloadedAlbum>.from(_albums);
    sorted.sort((a, b) => b.lastUpdatedMs.compareTo(a.lastUpdatedMs));
    return List.unmodifiable(sorted);
  }

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    _albums.clear();
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw) as List<dynamic>;
        for (final item in decoded) {
          if (item is Map<String, dynamic>) {
            final album = DownloadedAlbum.fromJson(item);
            if (album != null) _albums.add(album);
          }
        }
      } catch (_) {
        // Corrupted registry should never crash the app.
      }
    }
    _loaded = true;
  }

  /// Records [deltaTracks] newly downloaded tracks for an album.
  ///
  /// [totalTracks] should be the album's full track count when known; pass 0
  /// when unknown (the album is treated as a single-track entry).
  Future<void> recordTracks({
    required String album,
    required String artist,
    String? coverUrl,
    int totalTracks = 0,
    int deltaTracks = 1,
  }) async {
    await ensureLoaded();
    final cleanedAlbum = album.trim().isEmpty ? 'Unknown Album' : album.trim();
    final cleanedArtist =
        artist.trim().isEmpty ? 'Unknown Artist' : artist.trim();
    final key = '$cleanedAlbum\u0000$cleanedArtist';

    final index = _albums.indexWhere((a) => a.key == key);
    final now = DateTime.now().millisecondsSinceEpoch;
    final effectiveTotal = totalTracks > 0 ? totalTracks : 1;

    if (index == -1) {
      _albums.add(DownloadedAlbum(
        album: cleanedAlbum,
        artist: cleanedArtist,
        coverUrl: coverUrl,
        totalTracks: effectiveTotal,
        downloadedTracks: deltaTracks.clamp(0, effectiveTotal).toInt(),
        lastUpdatedMs: now,
      ));
    } else {
      final existing = _albums[index];
      final total = totalTracks > 0 ? totalTracks : existing.totalTracks;
      final downloaded = (existing.downloadedTracks + deltaTracks).clamp(0, total).toInt();
      _albums[index] = existing.copyWith(
        coverUrl: coverUrl ?? existing.coverUrl,
        totalTracks: total,
        downloadedTracks: downloaded,
        lastUpdatedMs: now,
      );
    }
    await _save();
  }

  /// Marks an album as fully downloaded.
  Future<void> markComplete({
    required String album,
    required String artist,
    String? coverUrl,
    required int totalTracks,
  }) async {
    await ensureLoaded();
    final cleanedAlbum = album.trim().isEmpty ? 'Unknown Album' : album.trim();
    final cleanedArtist =
        artist.trim().isEmpty ? 'Unknown Artist' : artist.trim();
    final key = '$cleanedAlbum\u0000$cleanedArtist';
    final total = totalTracks > 0 ? totalTracks : 1;
    final now = DateTime.now().millisecondsSinceEpoch;

    final index = _albums.indexWhere((a) => a.key == key);
    if (index == -1) {
      _albums.add(DownloadedAlbum(
        album: cleanedAlbum,
        artist: cleanedArtist,
        coverUrl: coverUrl,
        totalTracks: total,
        downloadedTracks: total,
        lastUpdatedMs: now,
      ));
    } else {
      _albums[index] = _albums[index].copyWith(
        coverUrl: coverUrl ?? _albums[index].coverUrl,
        totalTracks: total,
        downloadedTracks: total,
        lastUpdatedMs: now,
      );
    }
    await _save();
  }

  Future<void> remove(String key) async {
    await ensureLoaded();
    _albums.removeWhere((a) => a.key == key);
    await _save();
  }

  /// One-time backfill from the device library: albums whose files live under
  /// the app's download folder are added to the registry so users who already
  /// downloaded albums before this feature still see them.
  Future<void> seedFromLibrary({
    required List<SongModel> songs,
    required String downloadRoot,
  }) async {
    await ensureLoaded();
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_seededKey) == true) return;
    if (songs.isEmpty || downloadRoot.trim().isEmpty) return;

    final root = downloadRoot.replaceAll('\\', '/');
    final grouped = <String, List<SongModel>>{};
    for (final song in songs) {
      final path = song.data.replaceAll('\\', '/');
      if (!path.startsWith(root)) continue;
      final album = (song.album ?? '').trim();
      final artist = (song.artist ?? '').trim();
      if (album.isEmpty) continue;
      final key = '$album\u0000$artist';
      grouped.putIfAbsent(key, () => []).add(song);
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    for (final entry in grouped.entries) {
      if (_albums.any((a) => a.key == entry.key)) continue;
      final first = entry.value.first;
      _albums.add(DownloadedAlbum(
        album: (first.album ?? 'Unknown Album').trim(),
        artist: (first.artist ?? 'Unknown Artist').trim(),
        totalTracks: entry.value.length,
        downloadedTracks: entry.value.length,
        lastUpdatedMs: now,
      ));
    }
    await prefs.setBool(_seededKey, true);
    await _save();
  }

  Future<void> clear() async {
    _albums.clear();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
    _loaded = true;
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = jsonEncode(_albums.map((a) => a.toJson()).toList());
    await prefs.setString(_key, raw);
  }
}
