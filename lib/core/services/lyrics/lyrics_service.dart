import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:u_player/core/services/go/go_backend_bridge.dart';

/// One timed word (or syllable) inside a lyric line.
class LyricWord {
  final Duration time;
  final String text;

  const LyricWord(this.time, this.text);
}

/// One timed line of lyrics.
class LyricLine {
  final Duration time;
  final String text;

  /// Word-by-word timings parsed from enhanced LRC (`<mm:ss.xx>` inline tags).
  /// Empty when the source only has line-level timing.
  final List<LyricWord> words;

  const LyricLine(this.time, this.text, {this.words = const []});

  bool get hasWordTiming => words.isNotEmpty;

  /// Index of the last word that has started at [position], or -1.
  int wordIndexAt(Duration position) {
    var index = -1;
    for (var i = 0; i < words.length; i++) {
      if (words[i].time <= position) {
        index = i;
      } else {
        break;
      }
    }
    return index;
  }
}

class LyricsResult {
  /// Word/line-synced lyrics, sorted by time. Null if the source only had
  /// plain (unsynced) lyrics, or nothing at all.
  final List<LyricLine>? synced;

  /// Plain-text lyrics, used as a fallback when there's no synced version.
  final String? plain;

  /// Where the lyrics came from, for debugging/attribution.
  final String source;

  const LyricsResult({this.synced, this.plain, this.source = ''});

  bool get hasSynced => synced != null && synced!.isNotEmpty;

  bool get hasAny => hasSynced || (plain != null && plain!.trim().isNotEmpty);

  bool get hasWordTiming =>
      hasSynced && synced!.any((line) => line.hasWordTiming);
}

/// Fetches lyrics for a track.
///
/// Order of preference:
/// 1. Embedded / sidecar `.lrc` through the Go backend (word-timed enhanced
///    LRC is preserved, so karaoke-style highlighting works offline).
/// 2. Online providers through the Go backend (Apple Music / QQ / Musixmatch /
///    LyricsPlus etc., which can return enhanced word timings).
/// 3. Lrclib over HTTP as a final, line-only fallback.
class LyricsService {
  static const String _base = 'https://lrclib.net/api';

  static const Map<String, String> _headers = {
    'User-Agent': 'UPlayer/2.2.0 (https://github.com/yourname/u_player)',
  };

  /// Source tag used by [LyricsResult] for Go-provided lyrics.
  static const String _goSource = 'uPlayer backend';

  Future<LyricsResult?> fetchLyrics({
    required String title,
    required String artist,
    String? album,
    Duration? duration,
    String? filePath,
  }) async {
    // 1. Embedded / sidecar lyrics. Never send a content:// URI to the native
    // extractor — it expects a real filesystem path.
    if (filePath != null && filePath.isNotEmpty && !filePath.startsWith('content://')) {
      final embedded = await _fetchFromGo(
        title: title,
        artist: artist,
        filePath: filePath,
        duration: duration,
        timeout: const Duration(seconds: 6),
      );
      final parsed = _parseLRC(embedded, source: 'Embedded');
      if (parsed != null && parsed.hasAny) return parsed;
    }

    // 2. Online providers via Go. These aggregate many sources and are the
    // only path that can produce word-level timings for most tracks.
    if (GoBackendBridge.instance.isAvailable) {
      final online = await _fetchFromGo(
        title: title,
        artist: artist,
        duration: duration,
        timeout: const Duration(seconds: 14),
      );
      final parsed = _parseLRC(online, source: _goSource);
      if (parsed != null && parsed.hasAny) return parsed;
    }

    // 3. Lrclib HTTP fallback (line-level only).
    try {
      final exact = await _getExact(
        title: title,
        artist: artist,
        album: album,
        duration: duration,
      );
      if (exact != null) return exact;
      return await _searchFallback(title: title, artist: artist);
    } catch (e, st) {
      print('[LyricsService] ERROR: $e');
      print('[LyricsService] STACK: $st');
      return null;
    }
  }

  Future<String> _fetchFromGo({
    required String title,
    required String artist,
    required Duration? duration,
    required Duration timeout,
    String filePath = '',
  }) async {
    try {
      final raw = await GoBackendBridge.instance
          .getLyricsLRC(
            trackName: title,
            artistName: artist,
            filePath: filePath,
            durationMs: duration?.inMilliseconds ?? 0,
          )
          .timeout(timeout);
      return raw.trim();
    } catch (e) {
      print('[LyricsService] Go backend lyrics failed: $e');
      return '';
    }
  }

  Future<LyricsResult?> _getExact({
    required String title,
    required String artist,
    String? album,
    Duration? duration,
  }) async {
    final params = <String, String>{
      'track_name': title,
      'artist_name': artist,
      if (album != null && album.isNotEmpty && album != 'Unknown Album') 'album_name': album,
      if (duration != null && duration.inSeconds > 0) 'duration': duration.inSeconds.toString(),
    };
    final uri = Uri.parse('$_base/get').replace(queryParameters: params);

    final response = await http.get(uri, headers: _headers).timeout(const Duration(seconds: 8));

    if (response.statusCode != 200) return null;
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    return _parse(data);
  }

  Future<LyricsResult?> _searchFallback({required String title, required String artist}) async {
    final uri = Uri.parse('$_base/search').replace(queryParameters: {
      'track_name': title,
      'artist_name': artist,
    });

    final response = await http.get(uri, headers: _headers).timeout(const Duration(seconds: 8));

    if (response.statusCode != 200) return null;

    final list = jsonDecode(response.body) as List<dynamic>;
    if (list.isEmpty) return null;
    return _parse(list.first as Map<String, dynamic>);
  }

  LyricsResult? _parse(Map<String, dynamic> data) {
    final syncedRaw = data['syncedLyrics'] as String?;
    final plain = data['plainLyrics'] as String?;

    if (syncedRaw == null || syncedRaw.trim().isEmpty) {
      if (plain == null || plain.trim().isEmpty) return null;
      return LyricsResult(plain: plain, source: 'lrclib');
    }

    final parsed = _parseLRC(syncedRaw, source: 'lrclib');
    if (parsed == null) {
      return plain == null || plain.trim().isEmpty
          ? null
          : LyricsResult(plain: plain, source: 'lrclib');
    }
    return LyricsResult(
      synced: parsed.synced,
      plain: plain ?? parsed.plain,
      source: 'lrclib',
    );
  }

  /// Matches a leading line timestamp e.g. `[01:23.45]` or `[1:23.4]`.
  static final RegExp _lineTagExp =
      RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');

  /// Matches inline word timestamps e.g. `<00:12.34>`.
  static final RegExp _wordTagExp =
      RegExp(r'<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>');

  /// Parses enhanced/plain LRC into timed lines. Returns null when the input
  /// contains no usable content.
  LyricsResult? _parseLRC(String raw, {required String source}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.toLowerCase() == '[instrumental:true]') {
      return LyricsResult(plain: 'Instrumental', source: source);
    }

    final lines = <LyricLine>[];

    // Normalize line endings: CRLF leaves a trailing '\r' that breaks matching.
    final normalized = trimmed.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final plainBuffer = StringBuffer();

    for (final rawLine in normalized.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      // Metadata-only lines ([ti:], [ar:], [by:], [offset:]) are not lyrics.
      final tags = _lineTagExp.allMatches(line).toList();
      if (tags.isEmpty) {
        // Keep untimed content for the plain fallback, but ignore metadata.
        if (!_looksLikeMetadata(line)) {
          plainBuffer.writeln(line);
        }
        continue;
      }

      // The lyric content is whatever follows the last leading timestamp tag.
      final content = line.substring(tags.last.end).trim();
      if (content.isEmpty) continue;

      final words = <LyricWord>[];
      final wordMatches = _wordTagExp.allMatches(content).toList();
      var text = content;

      if (wordMatches.isNotEmpty) {
        final buffer = StringBuffer();
        for (var i = 0; i < wordMatches.length; i++) {
          final match = wordMatches[i];
          final start = match.end;
          final end = i + 1 < wordMatches.length
              ? wordMatches[i + 1].start
              : content.length;
          final wordText = content.substring(start, end);
          if (wordText.isEmpty) continue;
          buffer.write(wordText);
          words.add(LyricWord(_tagToDuration(match), wordText));
        }
        text = buffer.toString().trim();
      }

      if (text.isEmpty) continue;

      // Emit one LyricLine per leading tag so repeated-line syntax
      // "[00:12.00][00:45.00]same line" produces two entries.
      for (final tag in tags) {
        final lineTime = _tagToDuration(tag);
        if (words.isNotEmpty) {
          // Word times are absolute, so repeated lines keep their own word
          // timings only when they were embedded; otherwise shift relative to
          // the line.
          final shifted = words.first.time == lineTime
              ? words
              : words
                  .map((w) => LyricWord(lineTime + (w.time - words.first.time), w.text))
                  .toList();
          lines.add(LyricLine(lineTime, text, words: shifted));
        } else {
          lines.add(LyricLine(lineTime, text));
        }
      }
    }

    if (lines.isEmpty) {
      final plain = plainBuffer.toString().trim();
      if (plain.isEmpty) return null;
      return LyricsResult(plain: plain, source: source);
    }

    // Guarantee chronological order regardless of source formatting — both the
    // overlay and the full-screen view assume ascending time.
    lines.sort((a, b) => a.time.compareTo(b.time));

    final plain = plainBuffer.toString().trim();
    return LyricsResult(
      synced: lines,
      plain: plain.isEmpty ? null : plain,
      source: source,
    );
  }

  static bool _looksLikeMetadata(String line) {
    // e.g. [ti:Song], [ar:Artist], [by:...], [offset:500]
    return RegExp(r'^\[[a-zA-Z][a-zA-Z0-9_]*:.*\]$').hasMatch(line);
  }

  static Duration _tagToDuration(RegExpMatch match) {
    final minutes = int.parse(match.group(1)!);
    final seconds = int.parse(match.group(2)!);
    final fraction = match.group(3);
    var millis = 0;
    if (fraction != null && fraction.isNotEmpty) {
      millis = fraction.length == 1
          ? int.parse(fraction) * 100
          : fraction.length == 2
              ? int.parse(fraction) * 10
              : int.parse(fraction);
    }
    return Duration(minutes: minutes, seconds: seconds, milliseconds: millis);
  }
}
