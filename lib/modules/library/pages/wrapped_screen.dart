import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:u_player/core/services/listening_stats/listening_stats_service.dart';
import 'package:u_player/core/services/player/playback_controller.dart';
import 'package:u_player/modules/library/widgets/app_gradient_background.dart';
import 'package:u_player/modules/library/widgets/label_chip.dart';

/// Spotify-Wrapped-style summary built from the minutes actually listened to.
///
/// Each page is a shareable card: a big intro, top songs, top artists, top
/// albums and a highlights page. The period can be switched between all-time
/// and the current calendar year.
class WrappedScreen extends StatefulWidget {
  const WrappedScreen({super.key});

  @override
  State<WrappedScreen> createState() => _WrappedScreenState();
}

class _WrappedScreenState extends State<WrappedScreen> {
  static const int _pageCount = 5;

  final PageController _pageController = PageController();
  final List<GlobalKey> _pageKeys = List.generate(_pageCount, (_) => GlobalKey());

  bool _thisYear = false;
  bool _isSharing = false;
  bool _isLoading = true;
  int _page = 0;
  _WrappedData _data = const _WrappedData.empty();

  static const List<String> _pageTitles = [
    'Your Year',
    'Top Songs',
    'Top Artists',
    'Top Albums',
    'Highlights',
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    await ListeningStatsService.instance.ensureLoaded();
    if (!mounted) return;
    setState(() {
      _data = _buildData();
      _isLoading = false;
    });
  }

  _WrappedData _buildData() {
    final songs = PlaybackController.instance.songs;
    final stats = ListeningStatsService.instance;
    final year = DateTime.now().year;

    final msBySong = <int, int>{};
    if (_thisYear) {
      msBySong.addAll(stats.perSongMsForYear(year));
    } else {
      for (final song in songs) {
        final ms = stats.totalMsForSong(song.id);
        if (ms > 0) msBySong[song.id] = ms;
      }
    }

    final entries = <_SongEntry>[];
    for (final song in songs) {
      final ms = msBySong[song.id] ?? 0;
      if (ms <= 0) continue;
      entries.add(_SongEntry(song: song, ms: ms));
    }
    entries.sort((a, b) => b.ms.compareTo(a.ms));

    final artistMs = <String, int>{};
    final albumMs = <String, int>{};
    for (final entry in entries) {
      final artist = _clean(entry.song.artist, 'Unknown Artist');
      final album = _clean(entry.song.album, 'Unknown Album');
      artistMs[artist] = (artistMs[artist] ?? 0) + entry.ms;
      albumMs[album] = (albumMs[album] ?? 0) + entry.ms;
    }

    final topArtists = _rankNames(artistMs);
    final topAlbums = _rankNames(albumMs);

    var totalMs = 0;
    for (final entry in entries) {
      totalMs += entry.ms;
    }

    // Busiest day, from real dated buckets only.
    final perDay = _thisYear ? stats.perDayMsForYear(year) : <DateTime, int>{};
    DateTime? busiestDay;
    var busiestMs = 0;
    perDay.forEach((day, ms) {
      if (ms > busiestMs) {
        busiestMs = ms;
        busiestDay = day;
      }
    });

    return _WrappedData(
      totalMs: totalMs,
      songsCount: entries.length,
      artistsCount: artistMs.length,
      albumsCount: albumMs.length,
      topSong: entries.isEmpty ? null : entries.first,
      topSongs: entries.take(5).toList(),
      topArtists: topArtists.take(5).toList(),
      topAlbums: topAlbums.take(5).toList(),
      busiestDay: busiestDay,
      busiestDayMs: busiestMs,
    );
  }

  List<_NameEntry> _rankNames(Map<String, int> map) {
    final list = map.entries
        .map((e) => _NameEntry(name: e.key, ms: e.value))
        .toList();
    list.sort((a, b) => b.ms.compareTo(a.ms));
    return list;
  }

  static String _clean(String? value, String fallback) {
    if (value == null || value.trim().isEmpty || value == '<unknown>') {
      return fallback;
    }
    return value;
  }

  Future<void> _sharePage() async {
    if (_isSharing || _page >= _pageKeys.length) return;
    setState(() => _isSharing = true);
    try {
      final boundary =
          _pageKeys[_page].currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return;

      final image = await boundary.toImage(pixelRatio: 3);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (byteData == null) return;

      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/uplayer_wrapped_$_page.png');
      await file.writeAsBytes(byteData.buffer.asUint8List(), flush: true);

      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, mimeType: 'image/png')],
          text: 'My uPlayer Wrapped · ${_pageTitles[_page]}',
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not share Wrapped: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isSharing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppGradientBackground(
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: Row(
                children: [
                  IconButton(
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.arrow_back, color: Colors.white),
                  ),
                  const Expanded(
                    child: LabelChip(
                      'Wrapped',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Share this page',
                    onPressed: _isLoading || _isSharing ? null : _sharePage,
                    icon: _isSharing
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.ios_share_rounded, color: Colors.white),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              child: _buildPeriodToggle(),
            ),
            Expanded(
              child: _isLoading
                  ? const Center(
                      child: CircularProgressIndicator(color: Colors.white),
                    )
                  : PageView.builder(
                      controller: _pageController,
                      itemCount: _pageCount,
                      onPageChanged: (index) => setState(() => _page = index),
                      itemBuilder: (context, index) {
                        return SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                          child: RepaintBoundary(
                            key: _pageKeys[index],
                            child: _WrappedCard(
                              data: _data,
                              thisYear: _thisYear,
                              index: index,
                            ),
                          ),
                        );
                      },
                    ),
            ),
            if (!_isLoading) _buildPageIndicator(),
          ],
        ),
      ),
    );
  }

  Widget _buildPeriodToggle() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(14),
      ),
      padding: const EdgeInsets.all(4),
      child: Row(
        children: [
          _toggleItem('All Time', !_thisYear, () {
            if (_thisYear) {
              setState(() => _thisYear = false);
              _load();
            }
          }),
          _toggleItem('This Year', _thisYear, () {
            if (!_thisYear) {
              setState(() => _thisYear = true);
              _load();
            }
          }),
        ],
      ),
    );
  }

  Widget _toggleItem(String text, bool selected, VoidCallback onTap) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(vertical: 9),
          decoration: BoxDecoration(
            color: selected
                ? Colors.white.withValues(alpha: 0.2)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          alignment: Alignment.center,
          child: Text(
            text,
            style: TextStyle(
              color: selected ? Colors.white : Colors.white60,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPageIndicator() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 18),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var i = 0; i < _pageCount; i++)
            GestureDetector(
              onTap: () => _pageController.animateToPage(
                i,
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeOutCubic,
              ),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 250),
                margin: const EdgeInsets.symmetric(horizontal: 4),
                width: i == _page ? 22 : 8,
                height: 8,
                decoration: BoxDecoration(
                  color: i == _page ? Colors.amberAccent : Colors.white24,
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _WrappedCard extends StatelessWidget {
  final _WrappedData data;
  final bool thisYear;
  final int index;

  const _WrappedCard({
    required this.data,
    required this.thisYear,
    required this.index,
  });

  static const List<List<Color>> _gradients = [
    [Color(0xFF7B2FF7), Color(0xFF3A0CA3), Color(0xFF0B0B0F)],
    [Color(0xFFFF6B6B), Color(0xFFB5179E), Color(0xFF10002B)],
    [Color(0xFF00B4D8), Color(0xFF0077B6), Color(0xFF03045E)],
    [Color(0xFFF9C74F), Color(0xFFF3722C), Color(0xFF1A0A00)],
    [Color(0xFF43AA8B), Color(0xFF277DA1), Color(0xFF02111B)],
  ];

  static const List<String> _pageTitles = [
    'YOUR YEAR',
    'TOP SONGS',
    'TOP ARTISTS',
    'TOP ALBUMS',
    'HIGHLIGHTS',
  ];

  @override
  Widget build(BuildContext context) {
    final colors = _gradients[index % _gradients.length];
    return Container(
      constraints: const BoxConstraints(minHeight: 520),
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
        ),
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: Colors.white24),
        boxShadow: [
          BoxShadow(
            color: colors.first.withValues(alpha: 0.35),
            blurRadius: 30,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.auto_awesome, color: Colors.amberAccent, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'uPlayer Wrapped · ${_pageTitles[index]}',
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                    letterSpacing: 1.2,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              _periodBadge(),
            ],
          ),
          const SizedBox(height: 22),
          ..._buildPageContent(context),
        ],
      ),
    );
  }

  Widget _periodBadge() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        thisYear ? 'THIS YEAR' : 'ALL TIME',
        style: const TextStyle(
          color: Colors.white70,
          fontSize: 9,
          letterSpacing: 1.1,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  List<Widget> _buildPageContent(BuildContext context) {
    switch (index) {
      case 0:
        return _introPage();
      case 1:
        return _songsPage();
      case 2:
        return _namesPage(
          title: 'Your artists, on repeat',
          entries: data.topArtists,
          icon: Icons.mic_external_on_rounded,
          emptyText: 'No artist stats yet.',
        );
      case 3:
        return _namesPage(
          title: 'Albums you kept coming back to',
          entries: data.topAlbums,
          icon: Icons.album_rounded,
          emptyText: 'No album stats yet.',
        );
      default:
        return _highlightsPage();
    }
  }

  List<Widget> _introPage() {
    final totalMinutes = data.totalMs ~/ 60000;
    return [
      Text(
        _formatMinutes(data.totalMs),
        style: const TextStyle(
          color: Colors.white,
          fontSize: 52,
          fontWeight: FontWeight.w900,
          height: 1,
          letterSpacing: -1,
        ),
      ),
      const SizedBox(height: 8),
      const Text(
        'minutes listened',
        style: TextStyle(color: Colors.white70, fontSize: 16),
      ),
      const SizedBox(height: 22),
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(
          children: [
            Expanded(
              child: _countStat(
                value: '${data.songsCount}',
                label: 'SONGS',
                icon: Icons.music_note_rounded,
              ),
            ),
            Expanded(
              child: _countStat(
                value: '${data.artistsCount}',
                label: 'ARTISTS',
                icon: Icons.people_alt_rounded,
              ),
            ),
            Expanded(
              child: _countStat(
                value: '${data.albumsCount}',
                label: 'ALBUMS',
                icon: Icons.album_rounded,
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 26),
      Text(
        _caption(totalMinutes),
        style: const TextStyle(
          color: Colors.white,
          fontSize: 22,
          height: 1.35,
          fontWeight: FontWeight.w700,
        ),
      ),
      const SizedBox(height: 18),
      Text(
        data.topSong == null
            ? 'Play something and your Wrapped will appear here.'
            : 'Swipe to see your most-played songs, artists and albums →',
        style: const TextStyle(color: Colors.white60, fontSize: 14),
      ),
    ];
  }

  Widget _countStat({
    required String value,
    required String label,
    required IconData icon,
  }) {
    return Column(
      children: [
        Icon(icon, color: Colors.amberAccent, size: 18),
        const SizedBox(height: 6),
        Text(
          value,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 22,
            fontWeight: FontWeight.w800,
          ),
        ),
        Text(
          label,
          style: const TextStyle(
            color: Colors.white54,
            fontSize: 9,
            letterSpacing: 1.1,
            fontWeight: FontWeight.w700,
          ),
        ),
      ],
    );
  }

  String _caption(int totalMinutes) {
    if (totalMinutes <= 0) return 'Your listening story starts now.';
    if (totalMinutes < 60) return 'A solid start. The playlist is warming up.';
    if (totalMinutes < 600) return 'You found your groove — and it sounds good.';
    if (totalMinutes < 3000) return 'Certified repeat-button enthusiast.';
    if (totalMinutes < 10000) return 'Your speakers have seen things.';
    return 'You basically live inside your headphones. Respect.';
  }

  List<Widget> _songsPage() {
    if (data.topSongs.isEmpty) return [_empty('No song stats yet.')];
    return [
      const Text(
        'The tracks that owned your headphones',
        style: TextStyle(
          color: Colors.white,
          fontSize: 22,
          height: 1.3,
          fontWeight: FontWeight.w700,
        ),
      ),
      const SizedBox(height: 20),
      for (var i = 0; i < data.topSongs.length; i++)
        _rankedRow(
          rank: i + 1,
          title: data.topSongs[i].song.title,
          subtitle: _WrappedScreenState._clean(
            data.topSongs[i].song.artist,
            'Unknown Artist',
          ),
          ms: data.topSongs[i].ms,
          highlight: i == 0,
        ),
    ];
  }

  List<Widget> _namesPage({
    required String title,
    required List<_NameEntry> entries,
    required IconData icon,
    required String emptyText,
  }) {
    if (entries.isEmpty) return [_empty(emptyText)];
    return [
      Text(
        title,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 22,
          height: 1.3,
          fontWeight: FontWeight.w700,
        ),
      ),
      const SizedBox(height: 20),
      for (var i = 0; i < entries.length; i++)
        _rankedRow(
          rank: i + 1,
          title: entries[i].name,
          subtitle: null,
          ms: entries[i].ms,
          highlight: i == 0,
          icon: icon,
        ),
    ];
  }

  List<Widget> _highlightsPage() {
    final day = data.busiestDay;
    return [
      const Text(
        'A few things we noticed',
        style: TextStyle(
          color: Colors.white,
          fontSize: 22,
          height: 1.3,
          fontWeight: FontWeight.w700,
        ),
      ),
      const SizedBox(height: 20),
      if (data.topSong != null)
        _highlightCard(
          label: 'MOST PLAYED SONG',
          title: data.topSong!.song.title,
          subtitle: _WrappedScreenState._clean(
            data.topSong!.song.artist,
            'Unknown Artist',
          ),
          ms: data.topSong!.ms,
          icon: Icons.music_note_rounded,
        ),
      if (data.topArtists.isNotEmpty) ...[
        const SizedBox(height: 14),
        _highlightCard(
          label: 'MOST PLAYED ARTIST',
          title: data.topArtists.first.name,
          subtitle: null,
          ms: data.topArtists.first.ms,
          icon: Icons.mic_external_on_rounded,
        ),
      ],
      if (data.topAlbums.isNotEmpty) ...[
        const SizedBox(height: 14),
        _highlightCard(
          label: 'MOST PLAYED ALBUM',
          title: data.topAlbums.first.name,
          subtitle: null,
          ms: data.topAlbums.first.ms,
          icon: Icons.album_rounded,
        ),
      ],
      if (day != null && data.busiestDayMs > 0) ...[
        const SizedBox(height: 14),
        _highlightCard(
          label: 'BIGGEST LISTENING DAY',
          title: _formatDay(day),
          subtitle: thisYear ? 'Your loudest day this year' : 'Your loudest day so far',
          ms: data.busiestDayMs,
          icon: Icons.local_fire_department_rounded,
        ),
      ],
      if (data.topSong == null)
        _empty('Play something and your highlights will appear here.'),
    ];
  }

  Widget _highlightCard({
    required String label,
    required String title,
    required String? subtitle,
    required int ms,
    required IconData icon,
  }) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white12),
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(icon, color: Colors.amberAccent, size: 22),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 9,
                    letterSpacing: 1.3,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Text(
            _formatMinutes(ms),
            style: const TextStyle(
              color: Colors.amberAccent,
              fontSize: 14,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _rankedRow({
    required int rank,
    required String title,
    required String? subtitle,
    required int ms,
    required bool highlight,
    IconData? icon,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: highlight
            ? Colors.white.withValues(alpha: 0.16)
            : Colors.white.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(16),
        border: highlight ? Border.all(color: Colors.white24) : null,
      ),
      child: Row(
        children: [
          SizedBox(
            width: 26,
            child: Text(
              '$rank',
              style: TextStyle(
                color: highlight ? Colors.amberAccent : Colors.white54,
                fontSize: highlight ? 20 : 16,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          if (icon != null) ...[
            Icon(icon, color: Colors.white38, size: 16),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (subtitle != null)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white54, fontSize: 11),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _formatMinutes(ms),
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _empty(String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Text(
        text,
        style: const TextStyle(color: Colors.white70, fontSize: 15),
      ),
    );
  }

  static String _formatDay(DateTime day) {
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${months[day.month - 1]} ${day.day}, ${day.year}';
  }
}

String _formatMinutes(int ms) {
  final minutes = ms ~/ 60000;
  final text = minutes.toString();
  final buffer = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    if (i > 0 && (text.length - i) % 3 == 0) buffer.write(',');
    buffer.write(text[i]);
  }
  return '${buffer.toString()} min';
}

class _SongEntry {
  final SongModel song;
  final int ms;

  const _SongEntry({required this.song, required this.ms});
}

class _NameEntry {
  final String name;
  final int ms;

  const _NameEntry({required this.name, required this.ms});
}

class _WrappedData {
  final int totalMs;
  final int songsCount;
  final int artistsCount;
  final int albumsCount;
  final _SongEntry? topSong;
  final List<_SongEntry> topSongs;
  final List<_NameEntry> topArtists;
  final List<_NameEntry> topAlbums;
  final DateTime? busiestDay;
  final int busiestDayMs;

  const _WrappedData({
    required this.totalMs,
    this.songsCount = 0,
    this.artistsCount = 0,
    this.albumsCount = 0,
    this.topSong,
    this.topSongs = const [],
    this.topArtists = const [],
    this.topAlbums = const [],
    this.busiestDay,
    this.busiestDayMs = 0,
  });

  const _WrappedData.empty()
      : totalMs = 0,
        songsCount = 0,
        artistsCount = 0,
        albumsCount = 0,
        topSong = null,
        topSongs = const [],
        topArtists = const [],
        topAlbums = const [],
        busiestDay = null,
        busiestDayMs = 0;
}
