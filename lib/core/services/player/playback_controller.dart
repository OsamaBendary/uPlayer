import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:path_provider/path_provider.dart';
import 'package:audio_waveforms/audio_waveforms.dart' hide PlayerState;
import 'package:u_player/core/services/access_to_files/access_service.dart';
import 'package:u_player/core/services/listening_stats/listening_stats_service.dart';
import 'package:u_player/core/services/play_count/play_count_service.dart';
import 'package:u_player/core/services/playback_state/playback_state_service.dart';

/// App-wide playback state.
class PlaybackController extends ChangeNotifier with WidgetsBindingObserver {
  PlaybackController._internal();
  static final PlaybackController instance = PlaybackController._internal();

  final LocalAudioRepository _audioRepository = LocalAudioRepository();
  final PlayCountService _playCountService = PlayCountService();
  final ListeningStatsService _listeningStats = ListeningStatsService.instance;
  final PlaybackStateService _playbackStateService = PlaybackStateService();
  final AudioPlayer audioPlayer = AudioPlayer();

  // Cached per album (falling back to per-song for tracks with no album),
  // so a library of thousands of songs only decodes artwork once per
  // unique album instead of once per track. Null value = "checked, no art".
  final Map<int, String?> _artworkUriCache = {};

  // Guards the queue rebuild that applies explicit queue edits. Never used for
  // artwork: rebuilding the source mid-track was the cause of songs stopping
  // on their own.
  bool _isRebuildingQueue = false;
  // Set while a rebuild is in flight so the next mutation (add/remove) is
  // re-applied instead of being silently dropped by the guard above.
  bool _rebuildPending = false;

  // Library refreshes that arrived while a track was playing are deferred
  // until playback pauses, so downloading/tagging never interrupts a song.
  bool _pendingLibraryRefresh = false;

  // Bounded error recovery: skip a failing source a few times, then stop
  // instead of spinning through the whole queue.
  int _consecutivePlaybackErrors = 0;
  bool _handlingPlaybackError = false;

  // Stall watchdog: some corrupt files freeze the decoder without raising an
  // error (the position only creeps ~1ms per second while the state flips
  // between PLAYING and BUFFERING). Every [_stallWindow] we compare the
  // position with the one at the start of the window; a healthy track
  // advances ~10s, a frozen one almost nothing.
  Timer? _stallTimer;
  Duration _stallAnchorPos = Duration.zero;
  DateTime _stallAnchorAt = DateTime.now();
  static const Duration _stallWindow = Duration(seconds: 10);
  static const Duration _stallMinProgress = Duration(seconds: 3);

  Timer? _stateSaveTimer;
  static const Duration _stateSaveInterval = Duration(seconds: 5);

  List<SongModel> songs = [];
  List<SongModel> queue = [];
  bool queueIsWholeLibrary = true;

  bool isLoading = true;
  int currentIndex = 0;

  final Map<int, List<double>> waveformCache = {};
  int? waveformLoadingId;
  int _waveformGeneration = 0;

  final Map<int, int> playCounts = {};

  bool isShuffleEnabled = false;
  LoopMode loopMode = LoopMode.off;
  bool isPlayOnce = false;
  Timer? _sleepTimer;
  Duration? sleepTimerDuration;
  int? _trackedSongId;
  bool _hasCountedCurrentPlayback = false;
  int? _listeningSongId;
  Duration? _lastListeningPosition;

  Future<void>? _initFuture;
  bool _listenersAttached = false;

  final ValueNotifier<bool> isPlayerScreenVisible = ValueNotifier<bool>(false);
  final ValueNotifier<bool> isMiniPlayerDismissed = ValueNotifier<bool>(false);

  SongModel? get currentSong => queue.isEmpty ? null : queue[currentIndex];
  bool get hasSleepTimer => _sleepTimer != null;

  Future<void> ensureInitialized() {
    _initFuture ??= _init();
    return _initFuture!;
  }

  Future<void> _init() async {
    try {
      final loaded = await _audioRepository.fetchLocalSongs();
      songs = loaded;
      queue = List.from(loaded);
      queueIsWholeLibrary = true;
      await _listeningStats.seedLegacyIfNeeded(songs);

      if (loaded.isNotEmpty) {
        var initialIndex = 0;
        var initialPosition = Duration.zero;

        final lastSongId = await _playbackStateService.getLastSongId();
        if (lastSongId != null) {
          final restoredIndex = queue.indexWhere((s) => s.id == lastSongId);
          if (restoredIndex != -1) {
            initialIndex = restoredIndex;
            initialPosition = await _playbackStateService.getLastPosition();
          }
        }

        currentIndex = initialIndex;
        await audioPlayer.setAudioSource(
          await _createPlaylist(queue, initialIndex: initialIndex),
          initialIndex: initialIndex,
          initialPosition: initialPosition,
        );
        _loadWaveformFor(queue[currentIndex]);
      }

      if (!_listenersAttached) {
        _listenersAttached = true;
        audioPlayer.currentIndexStream.listen((index) {
          if (index != null && index != currentIndex && index < queue.length) {
            if (isPlayOnce) {
              audioPlayer.pause();
              isPlayOnce = false;
            }
            currentIndex = index;
            _trackedSongId = null;
            _hasCountedCurrentPlayback = false;
            _listeningSongId = null;
            _lastListeningPosition = null;
            _resetStallWindow();
            _loadWaveformFor(queue[index]);
            _persistPlaybackState();
            notifyListeners();
          }
        });

        audioPlayer.errorStream.listen((error) {
          debugPrint('[PlaybackController] playback error: $error');
          unawaited(_handlePlaybackError(error));
        });

        audioPlayer.playerStateStream.listen((state) {
          if (isPlayOnce && state.processingState == ProcessingState.completed) {
            audioPlayer.pause();
            isPlayOnce = false;
            notifyListeners();
          } else if (!state.playing) {
            _persistPlaybackState();
            if (_pendingLibraryRefresh) {
              _pendingLibraryRefresh = false;
              unawaited(_applyLibraryRefresh());
            }
          }
        });

        audioPlayer.positionStream.listen((position) {
          final song = currentSong;
          if (song == null) return;

          // Accumulate real listening time from small position deltas. Jumps
          // (seeks, restarts, source rebuilds) are ignored.
          final previous = _listeningSongId == song.id
              ? _lastListeningPosition
              : null;
          if (previous != null && audioPlayer.playing) {
            final delta = position - previous;
            if (delta > Duration.zero &&
                delta <= const Duration(seconds: 2)) {
              _listeningStats.recordListened(song.id, delta.inMilliseconds);
            }
          }
          _listeningSongId = song.id;
          _lastListeningPosition = position;

          if (_trackedSongId != song.id) {
            _trackedSongId = song.id;
            _hasCountedCurrentPlayback = false;
          }

          if (_hasCountedCurrentPlayback && position.inSeconds < 2) {
            _hasCountedCurrentPlayback = false;
          }

          // A source that has been playing for a few seconds is healthy again;
          // give the next failure a fresh retry budget.
          if (position.inSeconds >= 2 && _consecutivePlaybackErrors != 0) {
            _consecutivePlaybackErrors = 0;
          }

          if (_hasCountedCurrentPlayback) return;

          final totalMs = audioPlayer.duration?.inMilliseconds ?? song.duration ?? 0;
          if (totalMs <= 0) return;

          if (position.inMilliseconds >= (totalMs ~/ 2)) {
            _hasCountedCurrentPlayback = true;
            _registerPlay(song.id);
          }
        });
      }

      _startStateSaveTimer();
      _startStallWatchdog();
      WidgetsBinding.instance.addObserver(this);
    } catch (e) {
      debugPrint('[PlaybackController] Initialization error: $e');
    } finally {
      isLoading = false;
      notifyListeners();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      _persistPlaybackState();
      unawaited(_listeningStats.flush());
    }
  }

  Future<void> refreshLibrary() async {
    try {
      final loaded = await _audioRepository.fetchLocalSongs();
      songs = loaded;

      if (!queueIsWholeLibrary) {
        notifyListeners();
        return;
      }

      // Never rebuild the player source while a track is playing: that was
      // the mid-song stop bug. Apply the refresh once playback pauses.
      if (audioPlayer.playing) {
        _pendingLibraryRefresh = true;
        notifyListeners();
        return;
      }
      await _applyLibraryRefresh();
    } catch (e) {
      debugPrint('[PlaybackController] refreshLibrary error: $e');
    } finally {
      notifyListeners();
    }
  }

  Future<void> _applyLibraryRefresh() async {
    if (!queueIsWholeLibrary) return;
    final playing = currentSong;
    final position = audioPlayer.position;
    final wasPlaying = audioPlayer.playing;

    queue = List.from(songs);
    if (queue.isEmpty) {
      currentIndex = 0;
      return;
    }

    final newIndex = playing != null ? queue.indexWhere((s) => s.id == playing.id) : 0;
    currentIndex = newIndex == -1 ? 0 : newIndex;
    await audioPlayer.setAudioSource(
      await _createPlaylist(queue, initialIndex: currentIndex),
      initialIndex: currentIndex,
      initialPosition: position,
    );
    _resetStallWindow();
    if (wasPlaying) {
      await audioPlayer.play();
    }
  }

  /// MediaItem art URI for the notification/lock screen. Android's
  /// audio_service only loads `content://` artwork, and the MediaStore album
  /// art URI is available without decoding anything or touching the queue.
  Uri? _artUriForSong(SongModel song) {
    if (Platform.isAndroid && song.albumId != null && song.albumId! > 0) {
      return Uri.parse(
        'content://media/external/audio/albumart/${song.albumId}',
      );
    }
    final cached = _artworkUriCache[song.albumId ?? song.id];
    return cached != null ? Uri.parse(cached) : null;
  }

  Future<ConcatenatingAudioSource> _createPlaylist(List<SongModel> list, {int? initialIndex}) async {
    return ConcatenatingAudioSource(
      useLazyPreparation: true,
      children: List.generate(list.length, (i) => _audioSourceForSong(list[i])),
    );
  }

  Future<void> playSong(SongModel song) async {
    await ensureInitialized();
    final idx = songs.indexWhere((s) => s.id == song.id);
    if (idx == -1) return;
    await playQueue(songs, startIndex: idx);
  }

  Future<void> playQueue(List<SongModel> list, {required int startIndex}) async {
    await ensureInitialized();
    if (list.isEmpty) return;
    final clampedStart = startIndex.clamp(0, list.length - 1);

    final wasShuffled = isShuffleEnabled;
    if (wasShuffled) {
      await audioPlayer.setShuffleModeEnabled(false);
    }

    queue = List.from(list);
    queueIsWholeLibrary = _isSameSongs(queue, songs);
    currentIndex = clampedStart;

    await audioPlayer.setAudioSource(
      await _createPlaylist(queue, initialIndex: clampedStart),
      initialIndex: clampedStart,
    );
    _resetStallWindow();

    if (wasShuffled) {
      await audioPlayer.shuffle();
      await audioPlayer.setShuffleModeEnabled(true);
    }

    await audioPlayer.play();
    notifyListeners();
    _trackedSongId = null;
    _hasCountedCurrentPlayback = false;
    isPlayOnce = false;
    _persistPlaybackState();
  }

  bool _isSameSongs(List<SongModel> a, List<SongModel> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id) return false;
    }
    return true;
  }

  // --- Queue management ---

  AudioSource _audioSourceForSong(SongModel song) {
    return AudioSource.uri(
      Uri.file(song.data),
      tag: MediaItem(
        id: song.id.toString(),
        title: song.title,
        artist: song.artist == '<unknown>' ? 'Unknown Artist' : (song.artist ?? 'Unknown Artist'),
        album: song.album == '<unknown>' ? 'Unknown Album' : (song.album ?? 'Unknown Album'),
        artUri: _artUriForSong(song),
      ),
    );
  }

  /// Appends a song to the end of the current queue. Uses the player's
  /// incremental `add` when possible so the currently-playing source is never
  /// rebuilt (which could stop it mid-track).
  Future<void> addToQueue(SongModel song) async {
    await ensureInitialized();
    if (queue.isEmpty) {
      await playQueue([song], startIndex: 0);
      return;
    }
    queue.add(song);
    queueIsWholeLibrary = false;

    final source = audioPlayer.audioSource;
    if (source is ConcatenatingAudioSource) {
      try {
        await source.add(_audioSourceForSong(song));
      } catch (e) {
        debugPrint('[PlaybackController] incremental add failed: $e');
        await _rebuildCurrentQueuePreservingPlayback();
      }
    } else {
      await _rebuildCurrentQueuePreservingPlayback();
    }
    notifyListeners();
  }

  /// Removes the song at [index] from the queue, keeping playback in sync.
  /// Uses the player's incremental `removeAt` so other tracks keep playing;
  /// when the removed song is the one playing, playback moves to the next
  /// song instead of stopping dead.
  Future<void> removeFromQueue(int index) async {
    if (queue.isEmpty || index < 0 || index >= queue.length) return;

    final source = audioPlayer.audioSource;
    final canRemoveIncrementally =
        source is ConcatenatingAudioSource && !isShuffleEnabled;

    if (canRemoveIncrementally) {
      final concatenating = source;
      final wasPlaying = audioPlayer.playing;
      final removingCurrent = index == currentIndex;
      try {
        if (removingCurrent && index + 1 < queue.length) {
          // Move to the next source first so removing the current one does not
          // leave the player idle.
          await audioPlayer.seek(Duration.zero, index: index + 1);
        }
        await concatenating.removeAt(index);
        queue.removeAt(index);
        if (index < currentIndex) {
          currentIndex--;
        } else if (index == currentIndex && currentIndex >= queue.length) {
          currentIndex = queue.isEmpty ? 0 : queue.length - 1;
        }
        if (queue.isEmpty) {
          currentIndex = 0;
          _trackedSongId = null;
          await audioPlayer.stop();
        } else if (removingCurrent && wasPlaying && !audioPlayer.playing) {
          await audioPlayer.play();
        }
        queueIsWholeLibrary = false;
        notifyListeners();
        return;
      } catch (e) {
        debugPrint('[PlaybackController] incremental remove failed: $e');
      }
    }

    queue.removeAt(index);

    if (index < currentIndex) {
      currentIndex--;
    }
    if (queue.isEmpty) {
      currentIndex = 0;
      _trackedSongId = null;
      queueIsWholeLibrary = false;
      try {
        await audioPlayer.stop();
      } catch (e) {
        debugPrint('[PlaybackController] stop error: $e');
      }
      notifyListeners();
      return;
    }
    if (currentIndex >= queue.length) {
      currentIndex = queue.length - 1;
    }
    queueIsWholeLibrary = false;
    await _rebuildCurrentQueuePreservingPlayback();
    notifyListeners();
  }

  /// Jumps playback to the song at [index] in the current queue.
  Future<void> jumpToQueueIndex(int index) async {
    if (queue.isEmpty || index < 0 || index >= queue.length) return;
    currentIndex = index;
    try {
      await audioPlayer.seek(Duration.zero, index: index);
      _resetStallWindow();
      if (!audioPlayer.playing) {
        await audioPlayer.play();
      }
    } catch (e) {
      debugPrint('[PlaybackController] jumpToQueueIndex error: $e');
    }
    notifyListeners();
  }

  /// Drops the cached artwork for a song's album (and its temporary cover
  /// file) so the next playback rebuild re-reads it from the audio file.
  /// Call after embedding new artwork into a track.
  Future<void> invalidateArtworkCache(SongModel song) async {
    final cacheKey = song.albumId ?? song.id;
    _artworkUriCache.remove(cacheKey);
    try {
      final tempDir = await getTemporaryDirectory();
      final file = File('${tempDir.path}/u_player_art_$cacheKey.jpg');
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      debugPrint('[PlaybackController] invalidateArtworkCache error: $e');
    }
  }

  // --- Play counts ---

  Future<void> _registerPlay(int songId) async {
    final count = await _playCountService.incrementPlayCount(songId);
    playCounts[songId] = count;
    notifyListeners();
  }

  Future<int> getPlayCount(int songId) async {
    if (playCounts.containsKey(songId)) return playCounts[songId]!;
    final count = await _playCountService.getPlayCount(songId);
    playCounts[songId] = count;
    return count;
  }

  Future<void> clearPlayCounts() async {
    await _playCountService.clearAll();
    await _listeningStats.clearAll();
    playCounts.clear();
    notifyListeners();
  }

  // --- Shuffle ---

  Future<void> toggleShuffle() async {
    if (isShuffleEnabled) {
      await turnOffShuffle();
    } else {
      await shuffleThisList();
    }
  }

  Future<void> turnOffShuffle() async {
    await audioPlayer.setShuffleModeEnabled(false);
    isShuffleEnabled = false;
    notifyListeners();
  }

  Future<void> shuffleThisList() async {
    await audioPlayer.shuffle();
    await audioPlayer.setShuffleModeEnabled(true);
    isShuffleEnabled = true;
    notifyListeners();
  }

  Future<void> shuffleAllSongs() async {
    await _rebuildQueueToWholeLibraryPreservingPlayback();
    await audioPlayer.shuffle();
    await audioPlayer.setShuffleModeEnabled(true);
    isShuffleEnabled = true;
    notifyListeners();
  }

  // --- Repeat ---

  Future<void> cycleRepeatMode() async {
    switch (loopMode) {
      case LoopMode.off:
        await repeatThisList();
        break;
      case LoopMode.all:
        await repeatOneSong();
        break;
      case LoopMode.one:
        await repeatOff();
        break;
    }
  }

  Future<void> repeatOff() async {
    await audioPlayer.setLoopMode(LoopMode.off);
    loopMode = LoopMode.off;
    isPlayOnce = false;
    notifyListeners();
  }

  Future<void> playOnce() async {
    await audioPlayer.setLoopMode(LoopMode.off);
    loopMode = LoopMode.off;
    isPlayOnce = true;
    notifyListeners();
  }

  Future<void> repeatOneSong() async {
    await audioPlayer.setLoopMode(LoopMode.one);
    loopMode = LoopMode.one;
    isPlayOnce = false;
    notifyListeners();
  }

  Future<void> repeatThisList() async {
    await audioPlayer.setLoopMode(LoopMode.all);
    loopMode = LoopMode.all;
    isPlayOnce = false;
    notifyListeners();
  }

  Future<void> repeatAllSongs() async {
    await _rebuildQueueToWholeLibraryPreservingPlayback();
    await audioPlayer.setLoopMode(LoopMode.all);
    loopMode = LoopMode.all;
    isPlayOnce = false;
    notifyListeners();
  }

  Future<void> _rebuildQueueToWholeLibraryPreservingPlayback() async {
    if (queueIsWholeLibrary) return;

    final playing = currentSong;
    final position = audioPlayer.position;
    final wasPlaying = audioPlayer.playing;

    queue = List.from(songs);
    queueIsWholeLibrary = true;

    final newIndex = playing != null ? queue.indexWhere((s) => s.id == playing.id) : 0;
    currentIndex = newIndex == -1 ? 0 : newIndex;

    await audioPlayer.setAudioSource(
      await _createPlaylist(queue, initialIndex: newIndex),
      initialIndex: newIndex,
      initialPosition: position,
    );
    _resetStallWindow();
    if (wasPlaying) {
      await audioPlayer.play();
    }
  }

  /// Recovers from a source-level playback error by skipping to the next
  /// track, bounded so a broken library cannot spin forever. Without this a
  /// single failed source left the player silently stopped.
  Future<void> _handlePlaybackError(Object error) async {
    if (_handlingPlaybackError || queue.isEmpty) return;
    _handlingPlaybackError = true;
    try {
      _consecutivePlaybackErrors++;
      if (_consecutivePlaybackErrors > 3) {
        debugPrint(
          '[PlaybackController] too many playback errors; pausing (last: $error)',
        );
        await audioPlayer.pause();
        notifyListeners();
        return;
      }

      final nextIndex = currentIndex + 1;
      if (nextIndex >= queue.length) {
        await audioPlayer.pause();
        notifyListeners();
        return;
      }

      currentIndex = nextIndex;
      await audioPlayer.seek(Duration.zero, index: nextIndex);
      _resetStallWindow();
      if (!audioPlayer.playing) {
        await audioPlayer.play();
      }
      notifyListeners();
    } catch (e) {
      debugPrint('[PlaybackController] error recovery failed: $e');
    } finally {
      _handlingPlaybackError = false;
    }
  }

  // --- Stall watchdog ---

  void _resetStallWindow() {
    _stallAnchorPos = audioPlayer.position;
    _stallAnchorAt = DateTime.now();
  }

  void _startStallWatchdog() {
    _stallTimer?.cancel();
    _resetStallWindow();
    _stallTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final state = audioPlayer.processingState;
      final active = audioPlayer.playing &&
          (state == ProcessingState.ready ||
              state == ProcessingState.buffering);
      final pos = audioPlayer.position;
      final now = DateTime.now();

      // Paused/idle: nothing to watch. Restart the window.
      if (!active) {
        _stallAnchorPos = pos;
        _stallAnchorAt = now;
        return;
      }

      if (now.difference(_stallAnchorAt) < _stallWindow) return;

      final progressed = pos - _stallAnchorPos;
      _stallAnchorPos = pos;
      _stallAnchorAt = now;

      // Negative progress means the user seeked backwards; not a stall.
      if (progressed < Duration.zero) return;

      if (progressed < _stallMinProgress) {
        debugPrint(
          '[PlaybackController] stalled at $pos '
              '(advanced only ${progressed.inMilliseconds}ms in '
              '${_stallWindow.inSeconds}s); skipping',
        );
        unawaited(_handlePlaybackError('stalled at $pos'));
      }
    });
  }

  /// Rebuilds the queue with the current sources, preserving playback
  /// position and play/shuffle state. Used only for explicit queue edits that
  /// cannot be expressed incrementally; artwork never triggers a rebuild.
  /// Re-entrant-safe: a rebuild requested while one is already running is
  /// re-applied right after, so concurrent add/remove operations always end
  /// with the player sequence matching `queue`.
  Future<void> _rebuildCurrentQueuePreservingPlayback() async {
    if (_isRebuildingQueue) {
      _rebuildPending = true;
      return;
    }
    if (queue.isEmpty) return;
    _isRebuildingQueue = true;
    try {
      final playing = currentSong;
      final position = audioPlayer.position;
      final wasPlaying = audioPlayer.playing;
      final wasShuffled = isShuffleEnabled;

      if (wasShuffled) {
        await audioPlayer.setShuffleModeEnabled(false);
      }

      final newIndex = playing != null ? queue.indexWhere((s) => s.id == playing.id) : 0;
      currentIndex = newIndex == -1 ? 0 : newIndex;

      await audioPlayer.setAudioSource(
        await _createPlaylist(queue, initialIndex: currentIndex),
        initialIndex: currentIndex,
        initialPosition: position,
      );
      _resetStallWindow();

      if (wasShuffled) {
        await audioPlayer.shuffle();
        await audioPlayer.setShuffleModeEnabled(true);
      }

      if (wasPlaying) {
        await audioPlayer.play();
      }
    } catch (e) {
      debugPrint('[PlaybackController] queue rebuild error: $e');
    } finally {
      _isRebuildingQueue = false;
      if (_rebuildPending) {
        _rebuildPending = false;
        unawaited(_rebuildCurrentQueuePreservingPlayback());
      }
    }
  }

  // --- Playback state persistence ---

  void _startStateSaveTimer() {
    _stateSaveTimer?.cancel();
    _stateSaveTimer = Timer.periodic(_stateSaveInterval, (_) {
      _persistPlaybackState();
      unawaited(_listeningStats.flush());
    });
  }

  Future<void> _persistPlaybackState() async {
    final song = currentSong;
    if (song == null) return;
    await _playbackStateService.saveState(
      songId: song.id,
      position: audioPlayer.position,
    );
  }

  // --- Sleep timer ---

  void startSleepTimer(Duration duration) {
    _sleepTimer?.cancel();
    sleepTimerDuration = duration;
    _sleepTimer = Timer(duration, () {
      audioPlayer.pause();
      _sleepTimer = null;
      sleepTimerDuration = null;
      notifyListeners();
    });
    notifyListeners();
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    sleepTimerDuration = null;
    notifyListeners();
  }

  // --- Waveform extraction ---

  Future<void> _loadWaveformFor(SongModel song) async {
    if (waveformCache.containsKey(song.id)) return;
    final generation = ++_waveformGeneration;

    final file = File(song.data);
    final exists = await file.exists();
    debugPrint('WAVEFORM CHECK: "${song.title}" path=${song.data} exists=$exists');

    if (!exists) {
      debugPrint('WAVEFORM ABORT: file not directly readable, skipping extraction for "${song.title}"');
      return;
    }

    int durationMs = song.duration ?? 0;
    if (durationMs <= 0) {
      durationMs = audioPlayer.duration?.inMilliseconds ?? 0;
    }
    debugPrint('WAVEFORM DURATION: "${song.title}" durationMs=$durationMs');

    if (durationMs <= 0) {
      debugPrint('WAVEFORM ABORT: no usable duration for "${song.title}"');
      return;
    }

    if (generation != _waveformGeneration) return;
    waveformLoadingId = song.id;
    notifyListeners();

    final waveformController = PlayerController();
    try {
      const samplesPerSecond = 64;
      final sampleCount = ((durationMs / 1000) * samplesPerSecond).round().clamp(50, 4000);

      debugPrint('WAVEFORM START: "${song.title}" samples=$sampleCount');

      final data = await waveformController.extractWaveformData(
        path: song.data,
        noOfSamples: sampleCount,
      );

      debugPrint('WAVEFORM DONE: "${song.title}" got ${data.length} samples');

      // A newer track was selected while extraction was running; drop the
      // stale result instead of notifying the UI with the wrong waveform.
      if (generation != _waveformGeneration) return;

      waveformCache[song.id] = data;
      if (waveformLoadingId == song.id) waveformLoadingId = null;
      notifyListeners();
    } catch (e, st) {
      debugPrint('WAVEFORM FAILED: "${song.title}" — $e');
      debugPrint('$st');
      if (generation == _waveformGeneration && waveformLoadingId == song.id) {
        waveformLoadingId = null;
        notifyListeners();
      }
    } finally {
      waveformController.dispose();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sleepTimer?.cancel();
    _stateSaveTimer?.cancel();
    _stallTimer?.cancel();
    unawaited(_persistPlaybackState());
    unawaited(_listeningStats.flush());
    audioPlayer.dispose();
    isPlayerScreenVisible.dispose();
    isMiniPlayerDismissed.dispose();
    super.dispose();
  }
}