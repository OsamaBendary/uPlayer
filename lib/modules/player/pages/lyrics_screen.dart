import 'dart:async';

import 'package:flutter/material.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:u_player/core/services/lyrics/lyrics_service.dart';
import 'package:u_player/core/services/player/playback_controller.dart';
import 'package:u_player/core/theme/dynamic_gradient_background/dynamic_gradient_background.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

/// Full-screen lyrics view.
///
/// Synced lyrics highlight the current line *and* (when the source has
/// enhanced LRC word timings) the current word, karaoke style. Tapping any
/// line seeks playback to that line — tapping a word inside the active line
/// seeks to that exact word.
class LyricsScreen extends StatefulWidget {
  final SongModel song;
  final String heroTag;

  /// Stream providing audio playback progress to power auto-scrolling.
  final Stream<Duration>? positionStream;

  /// Seek callback supplied by the player screen. Falls back to the shared
  /// playback controller when omitted.
  final ValueChanged<Duration>? onSeek;

  const LyricsScreen({
    super.key,
    required this.song,
    required this.heroTag,
    this.positionStream,
    this.onSeek,
  });

  @override
  State<LyricsScreen> createState() => _LyricsScreenState();
}

class _LyricsScreenState extends State<LyricsScreen> {
  final LyricsService _lyricsService = LyricsService();
  late Future<LyricsResult?> _lyricsFuture;
  final ItemScrollController _itemScrollController = ItemScrollController();

  StreamSubscription<Duration>? _positionSubscription;
  List<LyricLine> _syncedLyrics = [];
  // -1 means "no line active yet" — avoids highlighting line 0 prematurely.
  int _currentActiveLyricIndex = -1;
  int _currentWordIndex = -1;

  @override
  void initState() {
    super.initState();
    _fetchLyrics();
  }

  void _fetchLyrics() {
    _lyricsFuture = _lyricsService
        .fetchLyrics(
          title: widget.song.title,
          artist: widget.song.artist ?? '',
          album: widget.song.album,
          duration: Duration(milliseconds: widget.song.duration ?? 0),
          filePath: widget.song.data,
        )
        .then((result) {
      // Guard against the widget being disposed while this future was in flight.
      if (!mounted) return result;

      if (result != null && result.hasSynced) {
        _syncedLyrics = result.synced!;
        _listenToAudioPosition();
      }
      return result;
    });
  }

  void _listenToAudioPosition() {
    final stream = widget.positionStream ??
        PlaybackController.instance.audioPlayer.positionStream;

    _positionSubscription = stream.listen((position) {
      if (!mounted || _syncedLyrics.isEmpty) return;

      var newIndex = -1;
      for (var i = 0; i < _syncedLyrics.length; i++) {
        if (position >= _syncedLyrics[i].time) {
          newIndex = i;
        } else {
          break;
        }
      }

      final newWordIndex = newIndex >= 0
          ? _syncedLyrics[newIndex].wordIndexAt(position)
          : -1;

      if (newIndex == _currentActiveLyricIndex &&
          newWordIndex == _currentWordIndex) {
        return;
      }

      final lineChanged = newIndex != _currentActiveLyricIndex;
      setState(() {
        _currentActiveLyricIndex = newIndex;
        _currentWordIndex = newWordIndex;
      });

      if (lineChanged && newIndex != -1 && _itemScrollController.isAttached) {
        _itemScrollController.scrollTo(
          index: newIndex,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic,
          alignment: 0.4, // Keeps active line slightly above center
        );
      }
    });
  }

  void _seekTo(Duration position) {
    final onSeek = widget.onSeek;
    if (onSeek != null) {
      onSeek(position);
    } else {
      PlaybackController.instance.audioPlayer.seek(position);
    }
  }

  @override
  void dispose() {
    _positionSubscription?.cancel();
    super.dispose();
  }

  void _handleVerticalDragEnd(BuildContext context, DragEndDetails details) {
    if ((details.primaryVelocity ?? 0) > 250) {
      Navigator.of(context).maybePop();
    }
  }

  void _handleHorizontalDragEnd(BuildContext context, DragEndDetails details) {
    if ((details.primaryVelocity ?? 0).abs() > 250) {
      Navigator.of(context).maybePop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: DynamicGradientBackground(
        songId: widget.song.id,
        child: SafeArea(
          child: Column(
            children: [
              // --- Header ---
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(
                  children: [
                    Hero(
                      tag: widget.heroTag,
                      child: Material(
                        color: Colors.transparent,
                        child: IconButton(
                          icon: const Icon(Icons.keyboard_arrow_down_rounded,
                              color: Colors.white, size: 32),
                          onPressed: () => Navigator.of(context).pop(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.song.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Text(
                            widget.song.artist ?? 'Unknown Artist',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 14,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(Icons.touch_app_rounded,
                        color: Colors.white38, size: 18),
                  ],
                ),
              ),

              // --- Lyrics Body ---
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onVerticalDragEnd: (details) =>
                      _handleVerticalDragEnd(context, details),
                  onHorizontalDragEnd: (details) =>
                      _handleHorizontalDragEnd(context, details),
                  child: FutureBuilder<LyricsResult?>(
                    future: _lyricsFuture,
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting) {
                        return const Center(
                          child: CircularProgressIndicator(color: Colors.white),
                        );
                      }

                      final result = snapshot.data;

                      // 1. No lyrics found at all
                      if (result == null || !result.hasAny) {
                        return const Center(
                          child: Text(
                            'No lyrics found for this track',
                            style: TextStyle(
                                color: Colors.white54, fontSize: 16),
                          ),
                        );
                      }

                      // 2. CASE A: Synced Lyrics Available -> Auto-scrolling List
                      if (result.hasSynced) {
                        return ScrollablePositionedList.builder(
                          physics: const BouncingScrollPhysics(),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 28, vertical: 100),
                          itemCount: _syncedLyrics.length,
                          itemScrollController: _itemScrollController,
                          itemBuilder: (context, index) {
                            final line = _syncedLyrics[index];
                            final isActive = index == _currentActiveLyricIndex;

                            return Padding(
                              padding:
                                  const EdgeInsets.symmetric(vertical: 12.0),
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => _seekTo(line.time),
                                child: AnimatedDefaultTextStyle(
                                  duration: const Duration(milliseconds: 250),
                                  style: TextStyle(
                                    color:
                                        isActive ? Colors.white : Colors.white38,
                                    fontSize: isActive ? 24 : 20,
                                    height: 1.5,
                                    fontWeight: isActive
                                        ? FontWeight.bold
                                        : FontWeight.w500,
                                    letterSpacing: 0.5,
                                  ),
                                  child: line.hasWordTiming
                                      ? _buildWordLine(
                                          line,
                                          isActive: isActive,
                                          activeWord: isActive
                                              ? _currentWordIndex
                                              : -1,
                                        )
                                      : Text(
                                          line.text,
                                          textAlign: TextAlign.center,
                                        ),
                                ),
                              ),
                            );
                          },
                        );
                      }

                      // 3. CASE B: Plain (Unsynced) Lyrics Fallback
                      return SingleChildScrollView(
                        physics: const BouncingScrollPhysics(),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 28, vertical: 20),
                        child: Text(
                          result.plain ?? '',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 20,
                            height: 1.8,
                            fontWeight: FontWeight.w500,
                            letterSpacing: 0.5,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWordLine(
    LyricLine line, {
    required bool isActive,
    required int activeWord,
  }) {
    if (!isActive) {
      return Text(line.text, textAlign: TextAlign.center);
    }

    return Text.rich(
      TextSpan(
        children: [
          for (var i = 0; i < line.words.length; i++)
            WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _seekTo(line.words[i].time),
                child: Text(
                  line.words[i].text,
                  style: TextStyle(
                    color: i < activeWord
                        ? Colors.white70
                        : i == activeWord
                            ? Colors.amberAccent
                            : Colors.white38,
                    fontSize: 24,
                    height: 1.5,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.5,
                  ),
                ),
              ),
            ),
        ],
      ),
      textAlign: TextAlign.center,
    );
  }
}
