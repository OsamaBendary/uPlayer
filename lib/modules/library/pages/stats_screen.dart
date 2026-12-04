import 'package:flutter/material.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:u_player/core/models/library_group.dart';
import 'package:u_player/core/services/listening_stats/listening_stats_service.dart';
import 'package:u_player/core/services/player/playback_controller.dart';
import 'package:u_player/core/services/play_count/play_count_service.dart';
import 'package:u_player/modules/library/pages/wrapped_screen.dart';
import 'package:u_player/modules/library/widgets/app_gradient_background.dart';
import 'package:u_player/modules/library/widgets/label_chip.dart';

class StatsScreen extends StatefulWidget {
  const StatsScreen({super.key});

  @override
  State<StatsScreen> createState() => _StatsScreenState();
}

class _StatsScreenState extends State<StatsScreen> {
  Map<String, int> _playCounts = {};
  Map<String, int> _legacyMs = {};
  Map<String, int> _realMs = {};
  List<SongModel> _songs = [];
  int _viewMode = 0; // 0: Songs, 1: Artists, 2: Albums
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadStats();
    PlaybackController.instance.addListener(_loadStats);
  }

  @override
  void dispose() {
    PlaybackController.instance.removeListener(_loadStats);
    super.dispose();
  }

  Future<void> _loadStats() async {
    final counts = await PlayCountService().getAllPlayCounts();
    final stats = ListeningStatsService.instance;
    await stats.ensureLoaded();
    if (!mounted) return;
    setState(() {
      _playCounts = counts;
      _legacyMs = stats.legacyMs;
      _realMs = stats.realMs;
      _songs = PlaybackController.instance.songs;
      _isLoading = false;
    });
  }

  int _getSongPlayCount(SongModel song) {
    return _playCounts[song.id.toString()] ?? 0;
  }

  int _getSongMs(SongModel song) {
    final key = song.id.toString();
    return (_legacyMs[key] ?? 0) + (_realMs[key] ?? 0);
  }

  Color _getRankColor(int index) {
    if (index == 0) return const Color(0xFFFFD700);
    if (index == 1) return const Color(0xFFC0C0C0);
    if (index == 2) return const Color(0xFFCD7F32);
    return Colors.white70;
  }

  Widget _buildToggle() {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(14),
      ),
      padding: const EdgeInsets.all(4),
      child: Row(
        children: [
          _buildToggleItem(0, 'Songs'),
          _buildToggleItem(1, 'Artists'),
          _buildToggleItem(2, 'Albums'),
        ],
      ),
    );
  }

  Widget _buildToggleItem(int mode, String text) {
    final isSelected = _viewMode == mode;
    return Expanded(
      child: GestureDetector(
        onTap: () => setState(() => _viewMode = mode),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: BoxDecoration(
            color: isSelected ? Colors.white.withValues(alpha: 0.2) : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          alignment: Alignment.center,
          child: Text(
            text,
            style: TextStyle(
              color: isSelected ? Colors.white : Colors.white60,
              fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSongsList() {
    final playedSongs = _songs.where((s) => _getSongMs(s) > 0).toList();
    playedSongs.sort((a, b) => _getSongMs(b).compareTo(_getSongMs(a)));

    if (playedSongs.isEmpty) return _buildEmptyState();

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 160),
      itemCount: playedSongs.length,
      itemBuilder: (context, index) {
        final song = playedSongs[index];
        return _buildStatRow(
          index: index,
          title: song.title,
          subtitle: song.artist ?? 'Unknown Artist',
          count: _getSongPlayCount(song),
          ms: _getSongMs(song),
          artworkId: song.id,
          artworkType: ArtworkType.AUDIO,
        );
      },
    );
  }

  Widget _buildArtistsList() {
    final artistGroups = groupSongsByArtist(_songs);
    final stats = <_GroupStat>[];
    for (final group in artistGroups) {
      int count = 0;
      int ms = 0;
      for (final song in group.songs) {
        count += _getSongPlayCount(song);
        ms += _getSongMs(song);
      }
      if (ms > 0) {
        stats.add(_GroupStat(
          name: group.name,
          count: count,
          ms: ms,
          representativeId: group.songs.first.id,
        ));
      }
    }
    stats.sort((a, b) => b.ms.compareTo(a.ms));

    if (stats.isEmpty) return _buildEmptyState();

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 160),
      itemCount: stats.length,
      itemBuilder: (context, index) {
        final stat = stats[index];
        return _buildStatRow(
          index: index,
          title: stat.name,
          subtitle: '${_formatMinutes(stat.ms)} total',
          count: stat.count,
          ms: stat.ms,
          artworkId: stat.representativeId,
          artworkType: ArtworkType.AUDIO,
        );
      },
    );
  }

  Widget _buildAlbumsList() {
    final albumGroups = groupSongsByAlbum(_songs);
    final stats = <_GroupStat>[];
    for (final group in albumGroups) {
      int count = 0;
      int ms = 0;
      for (final song in group.songs) {
        count += _getSongPlayCount(song);
        ms += _getSongMs(song);
      }
      if (ms > 0) {
        stats.add(_GroupStat(
          name: group.name,
          count: count,
          ms: ms,
          representativeId: group.songs.first.id,
        ));
      }
    }
    stats.sort((a, b) => b.ms.compareTo(a.ms));

    if (stats.isEmpty) return _buildEmptyState();

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 160),
      itemCount: stats.length,
      itemBuilder: (context, index) {
        final stat = stats[index];
        return _buildStatRow(
          index: index,
          title: stat.name,
          subtitle: '${_formatMinutes(stat.ms)} total',
          count: stat.count,
          ms: stat.ms,
          artworkId: stat.representativeId,
          artworkType: ArtworkType.AUDIO,
        );
      },
    );
  }

  Widget _buildStatRow({
    required int index,
    required String title,
    required String subtitle,
    required int count,
    required int ms,
    required int artworkId,
    required ArtworkType artworkType,
  }) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 24, vertical: 6),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 32,
            child: Text(
              '#${index + 1}',
              style: TextStyle(
                color: _getRankColor(index),
                fontWeight: FontWeight.bold,
                fontSize: 16,
              ),
            ),
          ),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              width: 48,
              height: 48,
              child: QueryArtworkWidget(
                id: artworkId,
                type: artworkType,
                nullArtworkWidget: Container(
                  color: Colors.white12,
                  child: const Icon(Icons.music_note, color: Colors.white38),
                ),
              ),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  subtitle,
                  style: const TextStyle(color: Colors.white60, fontSize: 13),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                _formatMinutes(ms),
                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
              ),
              Text(
                '$count plays',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return const Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.insert_chart_outlined, size: 48, color: Colors.white24),
          SizedBox(height: 16),
          Text(
            'No listening stats yet',
            style: TextStyle(color: Colors.white54, fontSize: 16),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AppGradientBackground(
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 24, bottom: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const LabelChip(
                    'Stats',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 26,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(width: 12),
                  TextButton.icon(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const WrappedScreen(),
                        ),
                      );
                    },
                    icon: const Icon(
                      Icons.auto_awesome,
                      color: Colors.amberAccent,
                      size: 18,
                    ),
                    label: const Text(
                      'Wrapped',
                      style: TextStyle(color: Colors.amberAccent),
                    ),
                    style: TextButton.styleFrom(
                      backgroundColor: Colors.white.withValues(alpha: 0.08),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            _buildToggle(),
            Expanded(
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator(color: Colors.white))
                  : (_viewMode == 0
                      ? _buildSongsList()
                      : _viewMode == 1
                          ? _buildArtistsList()
                          : _buildAlbumsList()),
            ),
          ],
        ),
      ),
    );
  }
}

class _GroupStat {
  final String name;
  final int count;
  final int ms;
  final int representativeId;

  _GroupStat({
    required this.name,
    required this.count,
    required this.ms,
    required this.representativeId,
  });
}

String _formatMinutes(int ms) {
  final minutes = ms ~/ 60000;
  if (minutes >= 60) {
    final hours = minutes ~/ 60;
    final rest = minutes % 60;
    return rest == 0 ? '$hours h' : '$hours h $rest min';
  }
  return '$minutes min';
}
