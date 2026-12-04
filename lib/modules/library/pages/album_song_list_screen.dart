import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:u_player/core/models/library_group.dart';
import 'package:u_player/core/services/player/playback_controller.dart';
import 'package:u_player/core/services/player/tap_preference.dart';
import 'package:u_player/core/theme/dynamic_gradient_background/dynamic_gradient_background.dart';
import 'package:u_player/modules/library/widgets/library_detail_header.dart';
import 'package:u_player/modules/library/widgets/smart_artwork_widget.dart';
import 'package:u_player/modules/library/widgets/song_options_dialog.dart';
import 'package:u_player/modules/library/widgets/song_swipe_to_queue.dart';
import 'package:u_player/modules/library/widgets/swipe_back_detector.dart';
import 'package:u_player/modules/player/pages/player_screen.dart';

/// One screen, two uses: an album's tracklist, and an artist's "all songs"
/// bar. Both need the same top-third-hero-header + song-list layout, just
/// with different data feeding it.
class AlbumSongListScreen extends StatefulWidget {
  final String title;
  final String subtitle;
  final List<SongModel> songs;
  final int artworkSongId;
  final String heroArtTag;
  final String heroTitleTag;
  final bool enableSorting;

  const AlbumSongListScreen._({
    required this.title,
    required this.subtitle,
    required this.songs,
    required this.artworkSongId,
    required this.heroArtTag,
    required this.heroTitleTag,
    this.enableSorting = false,
  });

  factory AlbumSongListScreen({required AlbumGroup album}) {
    final artTag = 'album-art-${album.name}-${album.artist}';
    final titleTag = 'album-name-${album.name}-${album.artist}';
    return AlbumSongListScreen._(
      title: album.name,
      subtitle: '${album.artist} • ${formatDuration(album.totalDuration)}',
      songs: album.songs,
      artworkSongId: album.representativeSong.id,
      heroArtTag: artTag,
      heroTitleTag: titleTag,
    );
  }

  factory AlbumSongListScreen.fromSongs({
    required String title,
    required String subtitle,
    required List<SongModel> songs,
    required int artworkSongId,
    required String heroArtTag,
    required String heroTitleTag,
    bool enableSorting = false,
  }) {
    return AlbumSongListScreen._(
      title: title,
      subtitle: subtitle,
      songs: songs,
      artworkSongId: artworkSongId,
      heroArtTag: heroArtTag,
      heroTitleTag: heroTitleTag,
      enableSorting: enableSorting,
    );
  }

  @override
  State<AlbumSongListScreen> createState() => _AlbumSongListScreenState();
}

class _AlbumSongListScreenState extends State<AlbumSongListScreen> {
  late final Future<Uint8List?> _artworkFuture;
  late final bool _isSingleAlbum = _computeIsSingleAlbum();
  late List<SongModel> _songs = List<SongModel>.from(widget.songs);
  _SongSort _sort = _SongSort.defaultOrder;

  bool _computeIsSingleAlbum() {
    if (widget.songs.isEmpty) return true;
    final firstAlbumId = widget.songs.first.albumId;
    return widget.songs.every((s) => s.albumId == firstAlbumId);
  }

  void _applySort(_SongSort sort) {
    final sorted = List<SongModel>.from(widget.songs);
    switch (sort) {
      case _SongSort.defaultOrder:
        break;
      case _SongSort.newestDownload:
        sorted.sort((a, b) => (b.dateAdded ?? 0).compareTo(a.dateAdded ?? 0));
        break;
      case _SongSort.oldestDownload:
        sorted.sort((a, b) => (a.dateAdded ?? 0).compareTo(b.dateAdded ?? 0));
        break;
      case _SongSort.title:
        sorted.sort(
          (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
        );
        break;
      case _SongSort.artist:
        sorted.sort((a, b) => (a.artist ?? '')
            .toLowerCase()
            .compareTo((b.artist ?? '').toLowerCase()));
        break;
    }
    setState(() {
      _sort = sort;
      _songs = sorted;
    });
  }

  @override
  void initState() {
    super.initState();
    // Fetched exactly once for the whole screen — every track's tile used
    // to independently call QueryArtworkWidget(id: song.id, ...), which for
    // an album means N separate on_audio_query round-trips for what's
    // almost always the exact same embedded image. This fetches the
    // representative track's artwork a single time and every tile below
    // just paints the same bytes via Image.memory.
    _artworkFuture = OnAudioQuery().queryArtwork(
      widget.artworkSongId,
      ArtworkType.AUDIO,
      size: 300,
      quality: 100,
      format: ArtworkFormat.PNG,
    );
  }

  Future<void> _playSong(SongModel song) async {
    // Queue exactly this screen's list (the album, or the artist's "all
    // songs") in order, starting at the tapped track — instead of jumping
    // into the full device library, which is what made playback feel like
    // it was skipping to random albums before.
    final startIndex = _songs.indexWhere((s) => s.id == song.id);
    await PlaybackController.instance.playQueue(_songs, startIndex: startIndex == -1 ? 0 : startIndex);
    if (!mounted) return;
    // Prevent opening a second PlayerScreen
    if (PlaybackController.instance.isPlayerScreenVisible.value) return;
    // When "open player on tap" is off, playback starts in the mini player
    // and the mini player is the way to open the full player screen.
    if (!songTapOpensPlayer.value) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        settings: const RouteSettings(name: PlayerScreen.routeName),
        // These are the same tags LibraryDetailHeader is using below, on
        // this exact screen. Handing them to PlayerScreen is what lets the
        // artwork/title fly from this header into the player on the way
        // in, and back into it here when you swipe the player down.
        builder: (_) => PlayerScreen(
          heroArtTag: widget.heroArtTag,
          heroTitleTag: widget.heroTitleTag,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SwipeBackDetector(
        child: DynamicGradientBackground(
          songId: widget.artworkSongId,
          child: SafeArea(
            bottom: false,
            child: Column(
              children: [
                LibraryDetailHeader(
                  artworkSongId: widget.artworkSongId,
                  title: widget.title,
                  subtitle: widget.subtitle,
                  heroArtTag: widget.heroArtTag,
                  heroTitleTag: widget.heroTitleTag,
                ),
                Expanded(
                  child: FutureBuilder<Uint8List?>(
                    future: _artworkFuture,
                    builder: (context, artworkSnapshot) {
                      final sharedArtwork = artworkSnapshot.data;
                      return Column(
                        children: [
                          if (widget.enableSorting) _buildSortBar(),
                          Expanded(
                            child: ListView.separated(
                              padding: const EdgeInsets.only(
                                left: 16,
                                right: 16,
                                top: 4,
                                bottom: 160,
                              ),
                              itemCount: _songs.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 4),
                              itemBuilder: (context, index) => _SongTile(
                                song: _songs[index],
                                sharedArtwork: sharedArtwork,
                                usePerSongArtwork: !_isSingleAlbum,
                                onTap: () => _playSong(_songs[index]),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSortBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
      child: Row(
        children: [
          const Icon(Icons.sort_rounded, color: Colors.white54, size: 16),
          const SizedBox(width: 8),
          const Text(
            'Sort',
            style: TextStyle(color: Colors.white54, fontSize: 12),
          ),
          const Spacer(),
          PopupMenuButton<_SongSort>(
            initialValue: _sort,
            onSelected: _applySort,
            color: const Color(0xFF1C1C22),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            itemBuilder: (context) => [
              for (final option in _SongSort.values)
                PopupMenuItem(
                  value: option,
                  child: Row(
                    children: [
                      Icon(
                        option.icon,
                        size: 16,
                        color: option == _sort
                            ? Colors.amberAccent
                            : Colors.white54,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        option.label,
                        style: TextStyle(
                          color: option == _sort
                              ? Colors.amberAccent
                              : Colors.white,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white12),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _sort.label,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 4),
                  const Icon(
                    Icons.keyboard_arrow_down_rounded,
                    color: Colors.white54,
                    size: 16,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _SongSort {
  defaultOrder('Default', Icons.queue_music_rounded),
  newestDownload('Newest downloads', Icons.download_done_rounded),
  oldestDownload('Oldest downloads', Icons.history_rounded),
  title('Title A–Z', Icons.sort_by_alpha_rounded),
  artist('Artist A–Z', Icons.person_rounded);

  final String label;
  final IconData icon;

  const _SongSort(this.label, this.icon);
}

class _SongTile extends StatelessWidget {
  final SongModel song;
  final Uint8List? sharedArtwork;
  final bool usePerSongArtwork;
  final VoidCallback onTap;

  const _SongTile({required this.song, required this.sharedArtwork, this.usePerSongArtwork = false, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final controller = PlaybackController.instance;

    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final isPlaying = controller.currentSong?.id == song.id;
        final duration = Duration(milliseconds: song.duration ?? 0);

        return SongSwipeToQueue(
          song: song,
          child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            onLongPress: () => SongOptionsDialog.show(context, song),
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
              decoration: BoxDecoration(
                color: isPlaying ? Colors.white.withAlpha(25) : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
                border: isPlaying
                    ? Border.all(color: Colors.white.withAlpha(38), width: 1)
                    : null,
              ),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: usePerSongArtwork
                        ? SmartArtworkWidget(
                            song: song,
                            width: 56,
                            height: 56,
                          )
                        : sharedArtwork != null
                            ? Image.memory(
                                sharedArtwork!,
                                width: 56,
                                height: 56,
                                fit: BoxFit.cover,
                              )
                            : SmartArtworkWidget(
                                song: song,
                                width: 56,
                                height: 56,
                              ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            if (isPlaying) ...[
                              const Icon(
                                Icons.graphic_eq_rounded,
                                size: 16,
                                color: Colors.white,
                              ),
                              const SizedBox(width: 6),
                            ],
                            Expanded(
                              child: Text(
                                song.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 15,
                                  fontWeight: isPlaying ? FontWeight.bold : FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          song.artist ?? 'Unknown Artist',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: isPlaying ? Colors.white70 : Colors.white54,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        formatDuration(duration),
                        style: TextStyle(
                          color: isPlaying ? Colors.white70 : Colors.white54,
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 4),
                      FutureBuilder<int>(
                        future: controller.getPlayCount(song.id),
                        builder: (context, snapshot) {
                          final count = snapshot.data ?? 0;
                          return Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.play_arrow_rounded,
                                size: 12,
                                color: isPlaying ? Colors.white70 : Colors.white38,
                              ),
                              const SizedBox(width: 2),
                              Text(
                                '$count',
                                style: TextStyle(
                                  color: isPlaying ? Colors.white70 : Colors.white38,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          ),
        );
      },
    );
  }
}