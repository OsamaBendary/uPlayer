import 'package:flutter/material.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:u_player/core/services/download/download_service.dart';
import 'package:u_player/core/services/download/downloaded_albums_service.dart';
import 'package:u_player/core/services/player/playback_controller.dart';
import 'package:u_player/core/utils/app_snackbar.dart';
import 'package:u_player/modules/library/pages/album_song_list_screen.dart';
import 'package:u_player/modules/library/widgets/app_gradient_background.dart';
import 'package:u_player/modules/library/widgets/label_chip.dart';
import 'package:u_player/modules/library/widgets/swipe_back_detector.dart';

/// Albums downloaded through uPlayer, tracked independently of the device
/// media scan. Tapping an album opens its local tracks when they are in the
/// library; otherwise it explains that the library has not caught up yet.
class DownloadedAlbumsScreen extends StatefulWidget {
  const DownloadedAlbumsScreen({super.key});

  @override
  State<DownloadedAlbumsScreen> createState() => _DownloadedAlbumsScreenState();
}

class _DownloadedAlbumsScreenState extends State<DownloadedAlbumsScreen> {
  List<DownloadedAlbum> _albums = [];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await DownloadedAlbumsService.instance.ensureLoaded();
    try {
      final root = await DownloadService().getDownloadDirectoryPath();
      await DownloadedAlbumsService.instance.seedFromLibrary(
        songs: PlaybackController.instance.songs,
        downloadRoot: root,
      );
    } catch (_) {
      // Seeding is best-effort; a missing folder must not hide the registry.
    }
    if (!mounted) return;
    setState(() {
      _albums = DownloadedAlbumsService.instance.albums;
      _isLoading = false;
    });
  }

  List<SongModel> _localSongsFor(DownloadedAlbum album) {
    final songs = PlaybackController.instance.songs;
    final matches = songs.where((song) {
      final songAlbum = (song.album ?? '').trim().toLowerCase();
      final wantedAlbum = album.album.trim().toLowerCase();
      if (songAlbum != wantedAlbum) return false;
      final songArtist = (song.artist ?? '').trim().toLowerCase();
      final wantedArtist = album.artist.trim().toLowerCase();
      return wantedArtist == 'unknown artist' ||
          songArtist == wantedArtist ||
          songArtist.contains(wantedArtist);
    }).toList();
    matches.sort((a, b) => (a.track ?? 0).compareTo(b.track ?? 0));
    return matches;
  }

  Future<void> _openAlbum(DownloadedAlbum album) async {
    final songs = _localSongsFor(album);
    if (songs.isEmpty) {
      AppSnackBar.show(
        'Tracks are not in the library scan yet. Pull to refresh the library.',
        context: context,
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AlbumSongListScreen.fromSongs(
          title: album.album,
          subtitle: '${album.artist} • ${songs.length} tracks',
          songs: songs,
          artworkSongId: songs.first.id,
          heroArtTag: 'downloaded-album-art-${album.album}',
          heroTitleTag: 'downloaded-album-title-${album.album}',
        ),
      ),
    );
  }

  Future<void> _confirmRemove(DownloadedAlbum album) async {
    final shouldRemove = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: const Color(0xFF222222),
        title: const Text(
          'Remove from tracking?',
          style: TextStyle(color: Colors.white),
        ),
        content: Text(
          'This only removes "${album.album}" from the downloaded list. '
          'The audio files stay on your device.',
          style: const TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (shouldRemove != true) return;
    await DownloadedAlbumsService.instance.remove(album.key);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return SwipeBackDetector(
      child: AppGradientBackground(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            leading: IconButton(
              icon: const Icon(Icons.arrow_back_ios_new_rounded,
                  color: Colors.white),
              onPressed: () => Navigator.pop(context),
            ),
            title: const LabelChip('Downloaded Albums'),
            actions: [
              if (_albums.isNotEmpty)
                IconButton(
                  tooltip: 'Clear list',
                  icon: const Icon(Icons.delete_sweep_rounded,
                      color: Colors.white70),
                  onPressed: () async {
                    await DownloadedAlbumsService.instance.clear();
                    await _load();
                  },
                ),
            ],
          ),
          body: SafeArea(
            child: _isLoading
                ? const Center(
                    child: CircularProgressIndicator(color: Colors.white),
                  )
                : _albums.isEmpty
                    ? _buildEmptyState()
                    : RefreshIndicator(
                        onRefresh: _load,
                        color: Colors.amberAccent,
                        backgroundColor: const Color(0xFF222222),
                        child: ListView.builder(
                          physics: const AlwaysScrollableScrollPhysics(
                            parent: BouncingScrollPhysics(),
                          ),
                          padding: const EdgeInsets.fromLTRB(20, 12, 20, 120),
                          itemCount: _albums.length,
                          itemBuilder: (context, index) {
                            final album = _albums[index];
                            return _buildAlbumRow(album);
                          },
                        ),
                      ),
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(24),
              ),
              child: const Icon(
                Icons.library_music_rounded,
                color: Colors.amberAccent,
                size: 34,
              ),
            ),
            const SizedBox(height: 18),
            const Text(
              'No downloaded albums yet',
              style: TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Download a track or a full album from the search tab and it '
              'will show up here, even before the library scan catches up.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white54, fontSize: 13, height: 1.4),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAlbumRow(DownloadedAlbum album) {
    return GestureDetector(
      onTap: () => _openAlbum(album),
      onLongPress: () => _confirmRemove(album),
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.3),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: album.coverUrl != null
                  ? Image.network(
                      album.coverUrl!,
                      width: 62,
                      height: 62,
                      fit: BoxFit.cover,
                      errorBuilder: (_, e, s) => _placeholderArt(),
                    )
                  : _placeholderArt(),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    album.album,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    album.artist,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white54, fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(
                      value: album.progress,
                      minHeight: 5,
                      backgroundColor: Colors.white12,
                      valueColor: AlwaysStoppedAnimation<Color>(
                        album.isComplete ? Colors.greenAccent : Colors.amberAccent,
                      ),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Row(
                    children: [
                      Text(
                        album.isComplete
                            ? 'Complete · ${album.totalTracks} tracks'
                            : '${album.downloadedTracks}/${album.totalTracks} tracks',
                        style: TextStyle(
                          color: album.isComplete
                              ? Colors.greenAccent
                              : Colors.white54,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        _relativeTime(album.lastUpdatedMs),
                        style: const TextStyle(
                          color: Colors.white38,
                          fontSize: 10,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Remove from list',
              icon: const Icon(Icons.close_rounded,
                  color: Colors.white38, size: 18),
              onPressed: () => _confirmRemove(album),
            ),
          ],
        ),
      ),
    );
  }

  Widget _placeholderArt() {
    return Container(
      width: 62,
      height: 62,
      color: Colors.white10,
      child: const Icon(Icons.album_rounded, color: Colors.white38, size: 28),
    );
  }

  static String _relativeTime(int ms) {
    final then = DateTime.fromMillisecondsSinceEpoch(ms);
    final diff = DateTime.now().difference(then);
    if (diff.inMinutes < 1) return 'just now';
    if (diff.inHours < 1) return '${diff.inMinutes}m ago';
    if (diff.inDays < 1) return '${diff.inHours}h ago';
    if (diff.inDays < 30) return '${diff.inDays}d ago';
    final months = diff.inDays ~/ 30;
    if (months < 12) return '${months}mo ago';
    return '${diff.inDays ~/ 365}y ago';
  }
}
