import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math' show min;
import 'dart:ui' as ui;

import 'package:audio_metadata_reader/audio_metadata_reader.dart' as md;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:palette_generator/palette_generator.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';


// ── Animated bottom sheet helper ────────────────────────────────────────────
Future<T?> _showSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  Color? backgroundColor,
  ShapeBorder? shape,
  bool useSafeArea = false,
  bool isDismissible = true,
  bool enableDrag = true,
}) {
  final ctrl = AnimationController(
    vsync: Navigator.of(context),
    duration: const Duration(milliseconds: 340),
  );
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    backgroundColor: backgroundColor ?? swt.bg,
    useSafeArea: useSafeArea,
    isDismissible: isDismissible,
    enableDrag: enableDrag,
    shape: shape ?? const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    transitionAnimationController: ctrl,
    builder: builder,
  );
}

// ── Themes ──────────────────────────────────────────────────────────────────

enum AppTheme { living, retro, glass }

class SWTheme {
  final String name;
  final Color accent;
  final Color bg;
  final Color surface;
  final Color surface2;
  final Color onSurface;
  final Color onSurface2;
  final Color navBg;
  final Color navIndicator;
  final Gradient? bgGradient;
  final bool useGrain;          // retro grain overlay
  final bool useBlur;           // glass blur cards
  final String fontFamily;

  const SWTheme({
    required this.name,
    required this.accent,
    required this.bg,
    required this.surface,
    required this.surface2,
    required this.onSurface,
    required this.onSurface2,
    required this.navBg,
    required this.navIndicator,
    this.bgGradient,
    this.useGrain = false,
    this.useBlur = false,
    this.fontFamily = '',
  });

  // Dynamic — accent injected at runtime from palette
  SWTheme withAccent(Color c) => SWTheme(
    name: name, accent: c, bg: bg, surface: surface, surface2: surface2,
    onSurface: onSurface, onSurface2: onSurface2, navBg: navBg,
    navIndicator: navIndicator, bgGradient: bgGradient,
    useGrain: useGrain, useBlur: useBlur, fontFamily: fontFamily,
  );
}

// ── Theme definitions ───────────────────────────────────────────────────────

/// 1. Living Color — dynamic palette extracted from album art
const _livingBase = SWTheme(
  name: 'Living Color',
  accent: Color(0xFF1DF284),
  bg: Color(0xFF0A0C10),
  surface: Color(0xFF14171F),
  surface2: Color(0xFF202531),
  onSurface: Color(0xFFF8FAFC),
  onSurface2: Color(0xFF94A3B8),
  navBg: Color(0xFF07080B),
  navIndicator: Color(0xFF242B38),
);

/// 2. Retro Warmth — vinyl/cassette warmth
const _retroTheme = SWTheme(
  name: 'Retro Warmth',
  accent: Color(0xFFE59830),
  bg: Color(0xFF16110B),
  surface: Color(0xFF241B12),
  surface2: Color(0xFF35271A),
  onSurface: Color(0xFFF7ECDA),
  onSurface2: Color(0xFFA8947D),
  navBg: Color(0xFF0F0C08),
  navIndicator: Color(0xFF423120),
  useGrain: true,
  fontFamily: 'monospace',
);

/// 3. Dark Glass — AMOLED + frosted glass + neon
const _glassTheme = SWTheme(
  name: 'Dark Glass',
  accent: Color(0xFF00F0FF),
  bg: Color(0xFF000000),
  surface: Color(0x1FFFFFFF),
  surface2: Color(0x33FFFFFF),
  onSurface: Color(0xFFFFFFFF),
  onSurface2: Color(0xA6FFFFFF),
  navBg: Color(0xB3000000),
  navIndicator: Color(0x3DFFFFFF),
  useBlur: true,
);

// ── ThemeNotifier ───────────────────────────────────────────────────────────

class ThemeNotifier extends ChangeNotifier {
  AppTheme _current = AppTheme.living;
  Color _dynamicAccent = const Color(0xFF1DB954);

  AppTheme get current => _current;

  SWTheme get theme {
    switch (_current) {
      case AppTheme.living:
        return _livingBase.withAccent(_dynamicAccent);
      case AppTheme.retro:
        return _retroTheme;
      case AppTheme.glass:
        return _glassTheme;
    }
  }

  void setTheme(AppTheme t) {
    _current = t;
    notifyListeners();
  }

  void setDynamicAccent(Color c) {
    if (_current == AppTheme.living) {
      _dynamicAccent = c;
      notifyListeners();
    }
  }
}

final themeNotifier = ThemeNotifier();

// shorthand used throughout UI
SWTheme get swt => themeNotifier.theme;

// legacy alias so existing `green` references keep compiling
Color get green => swt.accent;

const _exts = {
  '.mp3',
  '.m4a',
  '.aac',
  '.wav',
  '.ogg',
  '.opus',
  '.flac',
  '.webm',
};
const kRepo = String.fromEnvironment('REPO');
const kBuild = int.fromEnvironment('BUILD', defaultValue: 0);
const kTag = String.fromEnvironment('TAG', defaultValue: '');
const kYtApiBase = String.fromEnvironment('YT_API_BASE', defaultValue: '');
const kYtApiKey = String.fromEnvironment('YT_API_KEY', defaultValue: '');
final player = AudioPlayer();
final _paletteCache = <String, Color>{};

Future<void> _onSongChange(int? idx) async {
  if (idx == null || idx >= store.queue.length) return;
  final s = store.queue[idx];
  if (s.art == null) return;
  if (_paletteCache.containsKey(s.id)) {
    themeNotifier.setDynamicAccent(_paletteCache[s.id]!);
    return;
  }
  try {
    final bytes = await File(s.art!).readAsBytes();
    final img = MemoryImage(bytes);
    final gen = await PaletteGenerator.fromImageProvider(img, maximumColorCount: 16);
    final color = gen.vibrantColor?.color ??
        gen.dominantColor?.color ??
        swt.accent;
    _paletteCache[s.id] = color;
    themeNotifier.setDynamicAccent(color);
  } catch (_) {}
}

class LocalCache {
  Directory? _root;
  Future<void>? _initFuture;

  Future<void> init() async {
    final pending = _initFuture;
    if (pending != null) return pending;
    final future = _initialize();
    _initFuture = future;
    try {
      await future;
    } catch (_) {
      _initFuture = null;
      rethrow;
    }
  }

  Future<void> _initialize() async {
    _root = Directory(
      p.join((await getApplicationDocumentsDirectory()).path, 'cache'),
    );
    await Directory(p.join(_root!.path, 'art')).create(recursive: true);
    await Directory(p.join(_root!.path, 'lyrics')).create(recursive: true);
  }

  Future<File> _file(String dir, String name) async {
    await init();
    return File(p.join(_root!.path, dir, name));
  }

  Future<String?> saveArt(String id, List<int> bytes) async {
    if (bytes.isEmpty) return null;
    final file = await _file('art', '$id.img');
    try {
      await _atomicBytes(file, bytes);
      return await validFile(file.path) ? file.path : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> removeArt(String id) async {
    try {
      await (await _file('art', '$id.img')).delete();
    } catch (_) {}
  }

  Future<void> saveLyrics(String id, String? plain, String? synced) async {
    if ((plain == null || plain.isEmpty) && (synced == null || synced.isEmpty))
      return;
    final file = await _file('lyrics', '$id.json');
    await _atomicText(file, jsonEncode({'plain': plain, 'synced': synced}));
  }

  Future<Map<String, String?>?> readLyrics(String id) async {
    final file = await _file('lyrics', '$id.json');
    try {
      if (!await file.exists() || await file.length() == 0) return null;
      final value = jsonDecode(await file.readAsString());
      if (value is! Map) throw const FormatException('invalid lyric cache');
      final plain = value['plain'] as String?;
      final synced = value['synced'] as String?;
      if ((plain == null || plain.isEmpty) &&
          (synced == null || synced.isEmpty))
        return null;
      return {'plain': plain, 'synced': synced};
    } catch (_) {
      try {
        await file.delete();
      } catch (_) {}
      return null;
    }
  }

  Future<void> removeLyrics(String id) async {
    try {
      await (await _file('lyrics', '$id.json')).delete();
    } catch (_) {}
  }

  Future<void> remove(String id) async {
    for (final file in [
      await _file('art', '$id.img'),
      await _file('lyrics', '$id.json'),
    ]) {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  static Future<bool> validFile(String? path) async {
    if (path == null || path.isEmpty) return false;
    try {
      final file = File(path);
      return await file.exists() && await file.length() > 0;
    } catch (_) {
      return false;
    }
  }

  Future<void> _atomicBytes(File file, List<int> bytes) async {
    final tmp = File(
      '${file.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      if (Platform.isWindows && await file.exists()) await file.delete();
      await tmp.rename(file.path);
    } finally {
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> _atomicText(File file, String text) async {
    final tmp = File(
      '${file.path}.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await tmp.writeAsString(text, flush: true);
      await tmp.rename(file.path);
    } finally {
      if (await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
    }
  }
}

final List<String> lyricLog = [];
void _lyricLog(String s) {
  debugPrint(s);
  final t = DateTime.now().toIso8601String().substring(11, 19);
  lyricLog.add('$t  $s');
  if (lyricLog.length > 200) lyricLog.removeAt(0);
}

const _artAgent = 'SoundWave/1.0 (github.com/Havoczt/soundwave)';
const _maxArtBytes = 12 * 1024 * 1024;

class _ArtCandidate {
  final String url;
  final double score;
  const _ArtCandidate(this.url, this.score);
}

String _artKey(String value) =>
    _cleanTitle(value)
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
        .trim();

double _artScore(
  String title,
  String artist,
  String candidateTitle,
  String candidateArtist,
) {
  final titleScore = _similarity(_artKey(title), _artKey(candidateTitle));
  if (titleScore < 0.55) return 0;
  if (artist == 'Unknown artist' || artist.trim().isEmpty) return titleScore;
  final artistScore = _similarity(_artKey(artist), _artKey(candidateArtist));
  if (artistScore < 0.45) return 0;
  return titleScore * .7 + artistScore * .3;
}

String? _largeArtworkUrl(dynamic value) {
  if (value is! String || value.trim().isEmpty) return null;
  return value
      .replaceAll('100x100bb', '600x600bb')
      .replaceAll('200x200bb', '600x600bb')
      .replaceAll('300x300bb', '600x600bb');
}

Future<List<_ArtCandidate>> _fetchItunesArts(
  String title,
  String artist,
) async {
  try {
    final q = Uri.encodeComponent(
      artist == 'Unknown artist' ? title : '$title $artist',
    );
    final r = await http
        .get(
          Uri.parse(
            'https://itunes.apple.com/search?term=$q&media=music&entity=song&limit=10',
          ),
          headers: {'User-Agent': _artAgent},
        )
        .timeout(const Duration(seconds: 8));
    if (r.statusCode != 200) return [];
    final results = (jsonDecode(r.body) as Map)['results'] as List?;
    if (results == null) return [];
    return [
      for (final raw in results)
        if (raw is Map)
          if (_largeArtworkUrl(raw['artworkUrl100']) case final url?)
            if (_artScore(
                  title,
                  artist,
                  '${raw['trackName'] ?? ''}',
                  '${raw['artistName'] ?? raw['collectionArtistName'] ?? ''}',
                ) >=
                .55)
              _ArtCandidate(
                url,
                _artScore(
                  title,
                  artist,
                  '${raw['trackName'] ?? ''}',
                  '${raw['artistName'] ?? raw['collectionArtistName'] ?? ''}',
                ),
              ),
    ]..sort((a, b) => b.score.compareTo(a.score));
  } catch (_) {
    return [];
  }
}

Future<List<_ArtCandidate>> _fetchDeezerArts(
  String title,
  String artist,
) async {
  try {
    final q = Uri.encodeComponent(
      artist == 'Unknown artist' ? title : '$artist $title',
    );
    final r = await http
        .get(
          Uri.parse('https://api.deezer.com/search?q=$q&limit=10'),
          headers: {'User-Agent': _artAgent},
        )
        .timeout(const Duration(seconds: 8));
    if (r.statusCode != 200) return [];
    final data = (jsonDecode(r.body) as Map)['data'] as List?;
    if (data == null) return [];
    return [
      for (final raw in data)
        if (raw is Map)
          if (_largeArtworkUrl(raw['album']?['cover_xl']) case final url?)
            if (_artScore(
                  title,
                  artist,
                  '${raw['title'] ?? ''}',
                  '${raw['artist']?['name'] ?? ''}',
                ) >=
                .55)
              _ArtCandidate(
                url,
                _artScore(
                  title,
                  artist,
                  '${raw['title'] ?? ''}',
                  '${raw['artist']?['name'] ?? ''}',
                ),
              ),
    ]..sort((a, b) => b.score.compareTo(a.score));
  } catch (_) {
    return [];
  }
}

Future<List<_ArtCandidate>> _fetchLastFmArts(
  String title,
  String artist,
) async {
  if (artist == 'Unknown artist') return [];
  try {
    final t = Uri.encodeComponent(title);
    final a = Uri.encodeComponent(artist);
    final r = await http
        .get(
          Uri.parse(
            'https://ws.audioscrobbler.com/2.0/?method=track.getInfo&api_key=43693facbb24d1ac893a5d813b137c15&track=$t&artist=$a&format=json',
          ),
          headers: {'User-Agent': _artAgent},
        )
        .timeout(const Duration(seconds: 8));
    if (r.statusCode != 200) return [];
    final track = (jsonDecode(r.body) as Map)['track'] as Map?;
    final images = track?['album']?['image'] as List?;
    final foundTitle = '${track?['name'] ?? ''}';
    final foundArtist = '${track?['artist']?['name'] ?? artist}';
    final score = _artScore(title, artist, foundTitle, foundArtist);
    if (score < .55 || images == null) return [];
    final urls = <_ArtCandidate>[];
    for (final image in images.reversed) {
      if (image is Map) {
        final url = _largeArtworkUrl(image['#text']);
        if (url != null && !url.contains('2a96cbd8b46e442fc41c2b86b821562f')) {
          urls.add(_ArtCandidate(url, score));
        }
      }
    }
    return urls;
  } catch (_) {
    return [];
  }
}

Future<List<_ArtCandidate>> _fetchCoverArtArchive(
  String title,
  String artist,
) async {
  try {
    final q = Uri.encodeComponent(
      artist == 'Unknown artist'
          ? 'release:"$title"'
          : 'release:"$title" AND artist:"$artist"',
    );
    final mb = await http
        .get(
          Uri.parse(
            'https://musicbrainz.org/ws/2/release/?query=$q&limit=5&fmt=json',
          ),
          headers: {'User-Agent': _artAgent},
        )
        .timeout(const Duration(seconds: 8));
    if (mb.statusCode != 200) return [];
    final releases = (jsonDecode(mb.body) as Map)['releases'] as List?;
    if (releases == null) return [];
    final candidates = <_ArtCandidate>[];
    for (final raw in releases) {
      if (raw is! Map) continue;
      final mbid = raw['id'] as String?;
      if (mbid == null) continue;
      final ca = await http
          .get(
            Uri.parse('https://coverartarchive.org/release/$mbid/front-500'),
            headers: {'User-Agent': _artAgent},
          )
          .timeout(const Duration(seconds: 8));
      if (ca.statusCode == 200 || ca.statusCode == 307) {
        candidates.add(
          _ArtCandidate(
            ca.statusCode == 307
                ? (ca.headers['location'] ?? '')
                : 'https://coverartarchive.org/release/$mbid/front-500',
            .58,
          ),
        );
      }
      if (candidates.length >= 3) break;
    }
    return candidates.where((c) => c.url.isNotEmpty).toList();
  } catch (_) {
    return [];
  }
}

Future<bool> _isUsableArt(Uint8List bytes) async {
  if (bytes.isEmpty || bytes.length > _maxArtBytes) return false;
  try {
    final codec = await ui
        .instantiateImageCodec(bytes)
        .timeout(const Duration(seconds: 5));
    final frame = await codec.getNextFrame();
    final width = frame.image.width;
    final height = frame.image.height;
    final valid =
        width >= 64 && height >= 64 && width <= 4096 && height <= 4096;
    frame.image.dispose();
    codec.dispose();
    return valid;
  } catch (_) {
    return false;
  }
}

Future<Uint8List?> _downloadArt(String url) async {
  try {
    final r = await http
        .get(Uri.parse(url), headers: {'User-Agent': _artAgent})
        .timeout(const Duration(seconds: 12));
    if (r.statusCode != 200 || r.bodyBytes.length > _maxArtBytes) return null;
    final type = r.headers['content-type']?.toLowerCase() ?? '';
    if (type.isNotEmpty &&
        !type.startsWith('image/') &&
        !type.contains('octet-stream'))
      return null;
    final bytes = Uint8List.fromList(r.bodyBytes);
    return await _isUsableArt(bytes) ? bytes : null;
  } catch (_) {
    return null;
  }
}

Future<Uint8List?> _fetchArtBytes(String title, String artist) async {
  final results = await Future.wait<List<_ArtCandidate>>([
    _fetchItunesArts(title, artist),
    _fetchDeezerArts(title, artist),
    _fetchLastFmArts(title, artist),
    _fetchCoverArtArchive(title, artist),
  ]);
  final candidates = [for (final source in results) ...source]
    ..sort((a, b) => b.score.compareTo(a.score));
  final tried = <String>{};
  for (final candidate in candidates) {
    if (!tried.add(candidate.url)) continue;
    final bytes = await _downloadArt(candidate.url);
    if (bytes != null) return bytes;
  }
  return null;
}

double _similarity(String a, String b) {
  final s1 = a.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  final s2 = b.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  if (s1.isEmpty && s2.isEmpty) return 1;
  if (s1.isEmpty || s2.isEmpty) return 0;
  final freq = <String, int>{};
  for (final c in s1.split('')) freq[c] = (freq[c] ?? 0) + 1;
  var common = 0;
  for (final c in s2.split('')) {
    if ((freq[c] ?? 0) > 0) {
      common++;
      freq[c] = freq[c]! - 1;
    }
  }
  return common / (s1.length > s2.length ? s1.length : s2.length);
}

Future<String?> _fetchLyricsOvh(String title, String artist) async {
  if (artist == 'Unknown artist') return null;
  try {
    final url =
        'https://api.lyrics.ovh/v1/'
        '${Uri.encodeComponent(_cleanTitle(artist))}/'
        '${Uri.encodeComponent(_cleanTitle(title))}';
    _lyricLog('[lyrics] ovh GET $url');
    final r = await http
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 10));
    _lyricLog('[lyrics] ovh status ${r.statusCode}');
    if (r.statusCode != 200) return null;
    final j = jsonDecode(r.body) as Map;
    final txt = (j['lyrics'] as String?)?.trim();
    return (txt == null || txt.isEmpty) ? null : txt;
  } catch (e) {
    _lyricLog('[lyrics] ovh err $e');
    return null;
  }
}

String _cleanTitle(String t) {
  var s = t.replaceAll(RegExp(r'[\(\[][^\)\]]*[\)\]]'), ' ');
  s = s.replaceAll(
    RegExp(r'\s+(feat\.?|ft\.?)\s.*$', caseSensitive: false),
    ' ',
  );
  s = s.replaceAll(
    RegExp(
      r'\s*-?\s*(official( music)? (video|audio)|lyrics?( video)?|lyrical|full (video|song)|audio|video|hd|hq)\s*$',
      caseSensitive: false,
    ),
    ' ',
  );
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return s.isEmpty ? t.trim() : s;
}

Future<Map<String, String?>> _fetchLrcLibLyrics(
  String title,
  String artist, {
  int durMs = 0,
}) async {
  final unknown = artist == 'Unknown artist';
  final t = _cleanTitle(title);
  String enc(String x) => Uri.encodeComponent(x);

  _lyricLog('[lyrics] -- title="$t" artist="$artist" durMs=$durMs');

  Map? best;
  var bestScore = -1.0;
  final seen = <String>{};

  Future<void> collect(String url, {String tag = ''}) async {
    try {
      _lyricLog('[lyrics] $tag GET $url');
      final r = await http
          .get(
            Uri.parse(url),
            headers: {'User-Agent': 'SoundWave/1.0 (soundwave-app)'},
          )
          .timeout(const Duration(seconds: 12));
      _lyricLog('[lyrics] $tag status ${r.statusCode} len=${r.body.length}');
      if (r.statusCode != 200) return;
      dynamic decoded;
      try {
        decoded = jsonDecode(r.body);
      } catch (e) {
        _lyricLog('[lyrics] $tag parse err $e');
        return;
      }
      final list = decoded is List ? decoded : [decoded];
      _lyricLog('[lyrics] $tag results ${list.length}');
      for (final raw in list) {
        if (raw is! Map) continue;
        final id = raw['id'];
        if (id != null && !seen.add('$id')) continue;
        final synced = ((raw['syncedLyrics'] as String?) ?? '').trim();
        final plain = ((raw['plainLyrics'] as String?) ?? '').trim();
        if (synced.isEmpty && plain.isEmpty) continue;
        final rawTitle = (raw['trackName'] as String?) ?? '';
        final rawArtist = (raw['artistName'] as String?) ?? '';
        final ts = _similarity(t, rawTitle);
        final as = unknown ? 1.0 : _similarity(artist, rawArtist);
        _lyricLog(
          '[lyrics] $tag cand "$rawTitle" / "$rawArtist" '
          'ts=${ts.toStringAsFixed(2)} as=${as.toStringAsFixed(2)}',
        );
        if (ts < 0.45) continue;
        var score = ts + 0.45 * as;
        final d = raw['duration'];
        if (durMs > 0 && d is num) {
          final diff = (d * 1000 - durMs).abs();
          if (diff < 3000)
            score += 0.3;
          else if (diff > 20000)
            score -= 0.2;
        }
        if (synced.isNotEmpty) score += 0.05;
        if (score > bestScore) {
          bestScore = score;
          best = raw;
        }
      }
    } catch (e) {
      _lyricLog('[lyrics] $tag err $e');
    }
  }

  if (!unknown) {
    final dur = durMs > 0 ? '&duration=${(durMs / 1000).round()}' : '';
    await collect(
      'https://lrclib.net/api/get?artist_name=${enc(artist)}&track_name=${enc(t)}$dur',
      tag: 'get',
    );
  }
  if (best == null && !unknown) {
    await collect(
      'https://lrclib.net/api/search?track_name=${enc(t)}&artist_name=${enc(artist)}',
      tag: 's-ta',
    );
    await collect(
      'https://lrclib.net/api/search?q=${enc('$t $artist')}',
      tag: 's-q-ta',
    );
  }
  if (best == null) {
    await collect(
      'https://lrclib.net/api/search?track_name=${enc(t)}',
      tag: 's-t',
    );
    await collect('https://lrclib.net/api/search?q=${enc(t)}', tag: 's-q-t');
  }
  if (best == null) {
    final ovh = await _fetchLyricsOvh(title, artist);
    if (ovh != null) {
      _lyricLog('[lyrics] ovh HIT len=${ovh.length}');
      return {'plain': ovh, 'synced': null};
    }
  }
  if (best == null) {
    _lyricLog('[lyrics] -- NOTHING FOUND');
    return {'plain': null, 'synced': null};
  }
  final bestMap = best!;
  _lyricLog('[lyrics] -- BEST "${bestMap['trackName']}" score=$bestScore');
  final synced = ((bestMap['syncedLyrics'] as String?) ?? '').trim();
  final plain = ((bestMap['plainLyrics'] as String?) ?? '').trim();
  return {
    'plain': plain.isEmpty ? null : plain,
    'synced': synced.isEmpty ? null : synced,
  };
}

final _yt = YoutubeExplode();

class InvResult {
  final String videoId, title, author, thumbnail;
  final int lengthSeconds;
  InvResult({
    required this.videoId,
    required this.title,
    required this.author,
    required this.thumbnail,
    required this.lengthSeconds,
  });
}

class BatchDownloadTask {
  final String id, query;
  String status = 'Queued';
  double progress = 0;
  String? error;
  InvResult? result;

  BatchDownloadTask(this.id, this.query);

  bool get finished => status == 'Complete' || status == 'Skipped';
}

Future<List<InvResult>> invSearch(String q) async {
  final results = await _yt.search.search(q);
  return results
      .where((v) {
        final secs = v.duration?.inSeconds ?? 0;
        if (secs > 0 && (secs < 30 || secs > 600)) return false;
        final low = v.title.toLowerCase();
        const skip = [
          'tutorial', 'how to', 'course', 'learn', 'lesson',
          'lecture', 'guide', 'full course', 'explained', 'review',
          'podcast', 'interview', 'episode', 'react', 'reacts',
          'reaction', 'commentary', 'gameplay', 'highlights', 'trailer',
          'teaser', 'behind the scenes', 'documentary', 'what is',
          'beginners', 'masterclass', 'bootcamp', 'vlog',
        ];
        if (skip.any((k) => low.contains(k))) return false;
        return true;
      })
      .map(
        (v) => InvResult(
          videoId: v.id.value,
          title: v.title,
          author: v.author,
          thumbnail: v.thumbnails.highResUrl,
          lengthSeconds: v.duration?.inSeconds ?? 0,
        ),
      )
      .toList();
}

/// Fetch playlist videos via Invidious API (more reliable than youtube_explode for some playlists)
Future<List<InvResult>> invPlaylist(String playlistId) async {
  for (final host in _invHosts) {
    if (_deadHosts.contains(host)) continue;
    try {
      final uri = Uri.parse('$host/api/v1/playlists/$playlistId');
      final r = await http
          .get(uri, headers: {'User-Agent': 'SoundWave/1.0'})
          .timeout(const Duration(seconds: 12));
      if (r.statusCode != 200) {
        if (r.statusCode >= 500) _deadHosts.add(host);
        continue;
      }
      final data = jsonDecode(r.body);
      if (data is! Map) continue;
      final videos = data['videos'] as List? ?? [];
      final results = <InvResult>[];
      for (final v in videos.take(200)) {
        if (v is! Map) continue;
        final id = '${v['videoId'] ?? ''}';
        if (id.isEmpty) continue;
        results.add(InvResult(
          videoId: id,
          title: '${v['title'] ?? 'Unknown'}',
          author: '${v['author'] ?? ''}',
          thumbnail: (v['videoThumbnails'] is List && (v['videoThumbnails'] as List).isNotEmpty)
              ? '${(v['videoThumbnails'] as List).first['url'] ?? ''}'
              : '',
          lengthSeconds: (v['lengthSeconds'] as num?)?.toInt() ?? 0,
        ));
      }
      if (results.isNotEmpty) return results;
    } catch (_) {
      _deadHosts.add(host);
    }
  }
  return [];
}

const _invHosts = [
  'https://inv.nadeko.net',
  'https://invidious.nerdvpn.de',
  'https://invidious.tiekoetter.com',
  'https://invidious.f5.si',
  'https://yt.chocolatemoo53.com',
  'https://invidious.privacyredirect.com',
  'https://invidious.lunar.icu',
  'https://invidious.io.lol',
];

const _pipedHosts = [
  'https://pipedapi.kavin.rocks',
  'https://pipedapi.adminforge.de',
  'https://pipedapi.drgns.space',
];

final _deadHosts = <String>{};
String _lastStreamError = '';

class _AudioStream {
  final http.StreamedResponse response;
  final http.Client client;
  const _AudioStream(this.response, this.client);
}

Future<_AudioStream?> _tryGet(String urlStr, {int timeoutSec = 6}) async {
  final uri = Uri.parse(urlStr);
  final host = '${uri.scheme}://${uri.host}';
  if (_deadHosts.contains(host)) return null;
  final client = http.Client();
  try {
    final resp = await client
        .send(http.Request('GET', uri))
        .timeout(Duration(seconds: timeoutSec));
    if (resp.statusCode == 200) return _AudioStream(resp, client);
    client.close();
    if (resp.statusCode >= 500) _deadHosts.add(host);
    return null;
  } catch (_) {
    client.close();
    _deadHosts.add(host);
    return null;
  }
}

Future<_AudioStream?> _openAudioStream(String videoId) async {
  final failures = <String>[];

  if (kYtApiBase.isNotEmpty) {
    final client = http.Client();
    try {
      final url = Uri.parse('$kYtApiBase/audio?id=$videoId&key=$kYtApiKey');
      final resp = await client
          .send(http.Request('GET', url))
          .timeout(const Duration(seconds: 60));
      if (resp.statusCode == 200) return _AudioStream(resp, client);
      failures.add('ytapi:${resp.statusCode}');
      client.close();
    } catch (e) {
      client.close();
      failures.add('ytapi:${e.runtimeType}');
    }
  }

  for (final host in _invHosts) {
    final stream = await _tryGet('$host/latest_version?id=$videoId&itag=140');
    if (stream != null) return stream;
    failures.add('$host:fail');
  }

  for (final host in _pipedHosts) {
    if (_deadHosts.contains(host)) continue;
    final client = http.Client();
    try {
      final infoUrl = Uri.parse('$host/streams/$videoId');
      final infoResp = await client
          .get(infoUrl)
          .timeout(const Duration(seconds: 8));
      if (infoResp.statusCode == 200) {
        final j = jsonDecode(infoResp.body) as Map<String, dynamic>;
        final streams = (j['audioStreams'] as List? ?? []);
        final m4a = streams.where((s) =>
            (s['mimeType'] as String? ?? '').contains('mp4a')).toList();
        final best = m4a.isNotEmpty ? m4a : streams;
        if (best.isNotEmpty) {
          best.sort((a, b) =>
              (b['bitrate'] as int? ?? 0).compareTo(a['bitrate'] as int? ?? 0));
          final audioUrl = best.first['url'] as String?;
          if (audioUrl != null) {
            final stream = await _tryGet(audioUrl, timeoutSec: 8);
            if (stream != null) { client.close(); return stream; }
          }
        }
      }
      client.close();
      if (infoResp.statusCode >= 500) _deadHosts.add(host);
      failures.add('$host:${infoResp.statusCode}');
    } catch (e) {
      client.close();
      _deadHosts.add(host);
      failures.add('$host:${e.runtimeType}');
    }
  }

  try {
    final manifest = await _yt.videos.streamsClient
        .getManifest(videoId)
        .timeout(const Duration(seconds: 20));
    final audioOnly = manifest.audioOnly.toList();
    final m4a = audioOnly.where((s) => s.codec.mimeType.contains('mp4a')).toList();
    final opus = audioOnly.where((s) => s.codec.mimeType.contains('opus')).toList();
    final candidates = m4a.isNotEmpty ? m4a : opus;
    if (candidates.isEmpty) {
      failures.add('yt-explode:no-audio-stream');
    } else {
      candidates.sort((a, b) => b.bitrate.bitsPerSecond.compareTo(a.bitrate.bitsPerSecond));
      for (final s in candidates.take(3)) {
        final stream = await _tryGet(s.url.toString(), timeoutSec: 12);
        if (stream != null) return stream;
        failures.add('yt-explode:${s.codec.mimeType}:fail');
      }
    }
  } catch (e) {
    failures.add('yt-explode:${e.runtimeType}');
  }

  _lastStreamError = failures.join(', ');
  return null;
}

List<({int ms, String line})> parseLrc(String lrc) {
  final timeRe = RegExp(r'\[(\d+):(\d+)(?:[.:](\d+))?\]');
  final result = <({int ms, String line})>[];
  for (final rawLine in lrc.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final matches = timeRe.allMatches(line).toList();
    if (matches.isEmpty) continue;
    final text = line.substring(matches.last.end).trim();
    if (text.isEmpty) continue;
    for (final m in matches) {
      final mins = int.parse(m.group(1)!);
      final secs = int.parse(m.group(2)!);
      final frac = m.group(3);
      int ms = 0;
      if (frac != null) {
        if (frac.length == 1) {
          ms = int.parse(frac) * 100;
        } else if (frac.length == 2) {
          ms = int.parse(frac) * 10;
        } else {
          ms = int.parse(frac.substring(0, 3));
        }
      }
      result.add((ms: mins * 60000 + secs * 1000 + ms, line: text));
    }
  }
  result.sort((a, b) => a.ms.compareTo(b.ms));
  return result;
}

final store = Store();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await JustAudioBackground.init(
    androidNotificationChannelId: 'com.soundwave.audio',
    androidNotificationChannelName: 'SoundWave playback',
    androidNotificationOngoing: true,
    androidStopForegroundOnPause: true,
    artDownscaleWidth: 300,
    artDownscaleHeight: 300,
  );
  player.playbackEventStream.listen((_) {}, onError: (Object e, StackTrace _) {
    if (player.hasNext) {
      player.seekToNext();
    } else {
      player.stop();
    }
  });

  await store.load();
  player.currentIndexStream.listen(_onSongChange);
  runApp(const SoundWaveApp());
}

class SoundWaveApp extends StatelessWidget {
  const SoundWaveApp({super.key});
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: themeNotifier,
      builder: (context, _) {
        final t = themeNotifier.theme;
        return MaterialApp(
          title: 'SoundWave',
          debugShowCheckedModeBanner: false,
          theme: ThemeData(
            useMaterial3: true,
            brightness: Brightness.dark,
            fontFamily: t.fontFamily.isEmpty ? null : t.fontFamily,
            colorScheme: ColorScheme.dark(
              primary: t.accent,
              surface: t.surface,
              onSurface: t.onSurface,
            ),
            scaffoldBackgroundColor: t.bg,
            cardColor: t.surface,
            dividerColor: t.onSurface.withOpacity(0.08),
            sliderTheme: SliderThemeData(
              activeTrackColor: t.accent,
              thumbColor: t.accent,
              inactiveTrackColor: t.onSurface.withOpacity(0.15),
              overlayColor: t.accent.withOpacity(0.12),
              trackHeight: 3,
            ),
            chipTheme: ChipThemeData(
              backgroundColor: t.surface2,
              labelStyle: TextStyle(color: t.onSurface, fontSize: 12),
              side: BorderSide(color: t.onSurface.withOpacity(0.1)),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
            ),
            iconTheme: IconThemeData(color: t.onSurface2),
            textTheme: TextTheme(
              bodyMedium: TextStyle(color: t.onSurface2),
              bodySmall: TextStyle(color: t.onSurface2),
            ),
            navigationBarTheme: NavigationBarThemeData(
              backgroundColor: t.navBg,
              indicatorColor: t.navIndicator,
              labelTextStyle: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.selected)) {
                  return TextStyle(color: t.accent, fontWeight: FontWeight.bold, fontSize: 12);
                }
                return TextStyle(color: t.onSurface2, fontSize: 12);
              }),
              iconTheme: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.selected)) {
                  return IconThemeData(color: t.accent);
                }
                return IconThemeData(color: t.onSurface2);
              }),
            ),
            appBarTheme: AppBarTheme(
              backgroundColor: Colors.transparent,
              foregroundColor: t.onSurface,
              elevation: 0,
            ),
            inputDecorationTheme: InputDecorationTheme(
              filled: true,
              fillColor: t.surface2,
              hintStyle: TextStyle(color: t.onSurface2),
              prefixIconColor: t.onSurface2,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(30),
                borderSide: BorderSide.none,
              ),
            ),
            popupMenuTheme: PopupMenuThemeData(
              color: t.surface2,
              textStyle: TextStyle(color: t.onSurface),
            ),
            dialogTheme: DialogTheme(
              backgroundColor: t.surface,
              titleTextStyle: TextStyle(color: t.onSurface, fontSize: 18, fontWeight: FontWeight.w700),
              contentTextStyle: TextStyle(color: t.onSurface2),
            ),
            bottomSheetTheme: BottomSheetThemeData(
              backgroundColor: t.bg,
              modalBackgroundColor: t.bg,
            ),
            listTileTheme: ListTileThemeData(
              tileColor: Colors.transparent,
              textColor: t.onSurface,
              iconColor: t.onSurface2,
            ),
            progressIndicatorTheme: ProgressIndicatorThemeData(
              color: t.accent,
              linearTrackColor: t.onSurface.withOpacity(0.1),
            ),
            filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                backgroundColor: t.accent,
                foregroundColor: t.bg,
                textStyle: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ),
          home: const Home(),
        );
      },
    );
  }
}

class Song {
  final String id, path;
  String title, artist;
  String? art, lyrics, syncedLyrics;
  int dur;
  bool own;
  bool tagsBad;
  String? videoId;
  Song(
    this.id,
    this.title,
    this.artist,
    this.path, {
    this.art,
    this.lyrics,
    this.syncedLyrics,
    this.dur = 0,
    this.own = true,
    this.tagsBad = false,
    this.videoId,
  });
  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'artist': artist,
    'path': path,
    'art': art,
    'lyrics': lyrics,
    'syncedLyrics': syncedLyrics,
    'dur': dur,
    'own': own,
    'tagsBad': tagsBad,
    'videoId': videoId,
  };
  factory Song.fromJson(Map j) => Song(
    j['id'],
    j['title'],
    j['artist'],
    j['path'],
    art: j['art'],
    lyrics: j['lyrics'] ?? j['lyricsUrl'],
    syncedLyrics: j['syncedLyrics'],
    dur: j['dur'] ?? 0,
    own: j['own'] ?? true,
    tagsBad: j['tagsBad'] ?? false,
    videoId: j['videoId'],
  );
}

class Playlist {
  final String id;
  String name;
  List<String> ids;
  Playlist(this.id, this.name, this.ids);
  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'ids': ids};
  factory Playlist.fromJson(Map j) =>
      Playlist(j['id'], j['name'], List<String>.from(j['ids']));
}

class Store extends ChangeNotifier {
  List<Song> songs = [], queue = [];
  Set<String> liked = {};
  List<Playlist> lists = [];
  List<String> folders = [];
  List<String> recentIds = [];
  bool shuffle = false, ready = false;
  LoopMode loop = LoopMode.off;
  double speed = 1.0;
  DateTime? sleepAt;
  Timer? _sleep;
  String? busy, updateUrl, updateTag;
  double? updatePct;
  bool updating = false;
  final List<BatchDownloadTask> batchQueue = [];
  bool batchRunning = false;
  int batchCompleted = 0;
  int batchTotal = 0;
  String? batchMessage;
  Future<void>? _batchWorker;
  late SharedPreferences prefs;
  final cache = LocalCache();
  Timer? _saveTimer;
  Future<void> _saveInFlight = Future.value();

  Song? byId(String id) {
    for (final s in songs) {
      if (s.id == id) return s;
    }
    return null;
  }

  void ping() => notifyListeners();
  void touch() {
    save();
    notifyListeners();
  }

  Future<void> load() async {
    prefs = await SharedPreferences.getInstance();
    await cache.init();
    final raw = prefs.getString('songs');
    if (raw != null) {
      songs = (jsonDecode(raw) as List)
          .map((e) => Song.fromJson(e as Map))
          .where((s) => File(s.path).existsSync())
          .toList();
    }
    final pl = prefs.getString('lists');
    if (pl != null)
      lists = (jsonDecode(pl) as List)
          .map((e) => Playlist.fromJson(e as Map))
          .toList();
    liked = (prefs.getStringList('liked') ?? []).toSet();
    folders = prefs.getStringList('folders') ?? [];
    recentIds = prefs.getStringList('recents') ?? [];
    ready = true;
    notifyListeners();
    Permission.notification.request();
    checkUpdate();
  }

  void save() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 250), () {
      final songJson = jsonEncode(songs.map((s) => s.toJson()).toList());
      final listJson = jsonEncode(lists.map((l) => l.toJson()).toList());
      _saveInFlight = _saveInFlight.then((_) async {
        await prefs.setString('songs', songJson);
        await prefs.setString('lists', listJson);
        await prefs.setStringList('liked', liked.toList());
        await prefs.setStringList('folders', folders);
        await prefs.setStringList('recents', recentIds);
      });
    });
  }

  void like(String id) {
    liked.contains(id) ? liked.remove(id) : liked.add(id);
    touch();
  }

  Playlist newList(String name, {String? add}) {
    final l = Playlist(
      'p${DateTime.now().microsecondsSinceEpoch}',
      name,
      add != null ? [add] : [],
    );
    lists.add(l);
    touch();
    return l;
  }

  void addTo(Playlist l, String id) {
    if (!l.ids.contains(id)) l.ids.add(id);
    touch();
  }

  Future<void> checkUpdate() async {
    if (kRepo.isEmpty) return;
    try {
      final r = await http
          .get(
            Uri.parse('https://api.github.com/repos/$kRepo/releases/latest'),
            headers: {'Accept': 'application/vnd.github+json'},
          )
          .timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) return;
      final j = jsonDecode(r.body) as Map;
      final tag = '${j['tag_name']}';
      String? url;
      for (final a in (j['assets'] as List)) {
        if ('${a['name']}'.endsWith('.apk'))
          url = '${a['browser_download_url']}';
      }
      if (url != null && kTag.isNotEmpty && tag != kTag) {
        updateUrl = url;
        updateTag = tag;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<String> installUpdate() async {
    final url = updateUrl;
    if (url == null || updating) return '';
    updating = true;
    updatePct = 0;
    notifyListeners();
    try {
      final client = http.Client();
      final resp = await client.send(http.Request('GET', Uri.parse(url)));
      final total = resp.contentLength ?? 0;
      final file = File(
        p.join((await getTemporaryDirectory()).path, 'SoundWave-update.apk'),
      );
      final sink = file.openWrite();
      var got = 0;
      await for (final chunk in resp.stream) {
        sink.add(chunk);
        got += chunk.length;
        if (total > 0) {
          updatePct = got / total;
          notifyListeners();
        }
      }
      await sink.close();
      client.close();
      updating = false;
      updatePct = null;
      notifyListeners();
      await OpenFilex.open(
        file.path,
        type: 'application/vnd.android.package-archive',
      );
      return '';
    } catch (_) {
      updating = false;
      updatePct = null;
      notifyListeners();
      return 'Update failed. Check your connection and try again.';
    }
  }

  Future<String?> _saveArt(String id, List<int> bytes) async {
    final imageBytes = Uint8List.fromList(bytes);
    if (!await _isUsableArt(imageBytes)) return null;
    return cache.saveArt(id, imageBytes);
  }

  Future<void> _applyTags(Song s) async {
    try {
      final m = md.readMetadata(File(s.path), getImage: true);
      if ((m.title ?? '').trim().isNotEmpty) s.title = m.title!.trim();
      if ((m.artist ?? '').trim().isNotEmpty) s.artist = m.artist!.trim();
      final d = m.duration;
      if (d != null) s.dur = d.inMilliseconds;
      if (m.pictures.isNotEmpty) {
        final path = await _saveArt(s.id, m.pictures.first.bytes);
        if (path != null) s.art = path;
      }
    } catch (_) {}
  }

  Future<void> _enrich(Song s) async {
    s.tagsBad = s.artist == 'Unknown artist';
    if (s.tagsBad && s.art != null) {
      try { await File(s.art!).delete(); } catch (_) {}
      s.art = null;
    }
    if (s.art != null && !await LocalCache.validFile(s.art)) s.art = null;
    if (s.art == null && s.artist != 'Unknown artist') {
      final bytes = await _fetchArtBytes(s.title, s.artist);
      if (bytes != null) s.art = await _saveArt(s.id, bytes);
    }
    final cached = await cache.readLyrics(s.id);
    if (cached != null) {
      s.lyrics = cached['plain'];
      s.syncedLyrics = cached['synced'];
      return;
    }
    final lyricsMap = await _fetchLrcLibLyrics(s.title, s.artist, durMs: s.dur);
    if (lyricsMap['plain'] != null) s.lyrics = lyricsMap['plain'];
    if (lyricsMap['synced'] != null) s.syncedLyrics = lyricsMap['synced'];
    await cache.saveLyrics(s.id, s.lyrics, s.syncedLyrics);
  }

  Future<String> refreshTags() async {
    for (var i = 0; i < songs.length; i++) {
      busy = 'Reading tags ${i + 1} of ${songs.length}…';
      notifyListeners();
      await Future.delayed(Duration.zero);
      await _applyTags(songs[i]);
    }
    busy = null;
    touch();
    return 'Album art refreshed';
  }

  Future<String> reenrichAll() async {
    for (var i = 0; i < songs.length; i++) {
      busy = 'Fetching lyrics & artist ${i + 1} of ${songs.length}…';
      notifyListeners();
      await Future.delayed(Duration.zero);
      songs[i].lyrics = null;
      songs[i].syncedLyrics = null;
      await cache.removeLyrics(songs[i].id);
      await _enrich(songs[i]);
    }
    busy = null;
    touch();
    return 'Lyrics & artist info refreshed';
  }

  Future<String> downloadFromInvidious(
    InvResult result,
    void Function(double) onProgress,
  ) async {
    if (songs.any((s) => s.videoId == result.videoId)) {
      return 'Already in your library';
    }
    final dir = Directory(
      p.join((await getApplicationDocumentsDirectory()).path, 'music'),
    );
    await dir.create(recursive: true);
    final id = '${DateTime.now().microsecondsSinceEpoch}';
    final tempPath = p.join(dir.path, '.$id.part');
    String? path;
    try {
      for (var attempt = 1; attempt <= 3; attempt++) {
        final audio = await _openAudioStream(result.videoId);
        if (audio == null) {
          if (attempt == 3)
            return 'Could not get audio stream ($_lastStreamError)';
          await Future.delayed(Duration(seconds: attempt * 2));
          continue;
        }
        final resp = audio.response;
        final client = audio.client;
        String ext;
        if (resp.headers['x-audio-ext'] != null) {
          ext = '.${resp.headers['x-audio-ext']}';
        } else {
          final ct = resp.headers['content-type'] ?? '';
          if (ct.contains('webm') || ct.contains('opus')) {
            ext = '.webm';
          } else if (ct.contains('ogg')) {
            ext = '.ogg';
          } else {
            ext = '.m4a';
          }
        }
        path = p.join(dir.path, '$id$ext');
        final total = resp.contentLength ?? 0;
        var got = 0;
        IOSink? sink;
        try {
          sink = File(tempPath).openWrite();
          await resp.stream
              .timeout(const Duration(seconds: 10))
              .forEach((chunk) {
                sink!.add(chunk);
                got += chunk.length;
                if (total > 0) onProgress(got / total);
              })
              .timeout(const Duration(seconds: 90));
          await sink.flush();
          await sink.close();
          sink = null;
          await File(tempPath).rename(path);
          client.close();
          break;
        } catch (_) {
          client.close();
          try {
            await sink?.close();
          } catch (_) {}
          try {
            await File(tempPath).delete();
          } catch (_) {}
          path = null;
          if (attempt == 3)
            return 'Download interrupted. Check your connection and try again.';
          await Future.delayed(Duration(seconds: attempt * 2));
        }
      }
      final completedPath = path;
      if (completedPath == null || !await LocalCache.validFile(completedPath)) {
        if (completedPath != null) {
          try {
            await File(completedPath).delete();
          } catch (_) {}
        }
        return 'Download did not complete';
      }
      var title = result.title;
      var artist = result.author;
      artist = artist
          .replaceAll(RegExp(r'\s*-\s*Topic$', caseSensitive: false), '')
          .trim();
      final parts = title.split(' - ');
      if (parts.length > 1) {
        final candidate = parts.first.trim();
        final wordCount = candidate.split(RegExp(r'\s+')).length;
        if (wordCount <= 4) {
          artist = candidate;
          title = parts.sublist(1).join(' - ').trim();
        }
      }
      title = title
          .replaceAll(
            RegExp(
              r'\s*\(?(mp3\.pm|SpotiDownloader\.com|ytmp3\.cc|y2mate|tubidy|mp3juice|320kbps|fakaza|skull|beemp3s?|downloadming|djjohal|songspk|pagalworld|mrjatt|mp3paw|audiomack\.com|soundcloud\.com|Official\s*(Video|Audio|Lyric\s*Video|Music\s*Video)?)\)?\s*',
              caseSensitive: false,
            ),
            '',
          )
          .trim();
      title = _cleanTitle(title);
      final s = Song(
        id,
        title,
        artist,
        completedPath,
        own: true,
        videoId: result.videoId,
      );
      await _applyTags(s);
      songs.insert(0, s);
      await _enrich(s);
      touch();
      return '';
    } catch (e) {
      try {
        await File(tempPath).delete();
      } catch (_) {}
      if (path != null) {
        try {
          await File(path!).delete();
        } catch (_) {}
      }
      return 'Download failed: $e';
    }
  }

  bool _isPlaylistInput(String input) =>
      input.contains('youtube.com/playlist') ||
      (input.contains('youtube.com/watch') && input.contains('list=')) ||
      (input.contains('youtu.be/') && input.contains('list='));

  bool _isSpotifyPlaylist(String input) =>
      input.contains('open.spotify.com/playlist/') ||
      input.contains('spotify.com/playlist/') ||
      input.contains('spotify:playlist:');

  Future<List<Map<String, String>>> _fetchSpotifyPlaylist(String url) async {
    try {
      final idMatch = RegExp(
        r'(?:open\.spotify\.com/playlist/|spotify\.com/playlist/|spotify:playlist:)([a-zA-Z0-9]+)',
      ).firstMatch(url);
      if (idMatch == null) return [];

      final playlistId = idMatch.group(1)!;
      final pageUrl = 'https://open.spotify.com/playlist/$playlistId';

      final response = await http
          .get(Uri.parse(pageUrl))
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) return [];

      final jsonLdMatch = RegExp(
        r'<script type="application/ld\+json">(.+?)</script>',
        dotAll: true,
      ).firstMatch(response.body);

      if (jsonLdMatch != null) {
        try {
          final data = jsonDecode(jsonLdMatch.group(1)!) as Map;
          if (data['@type'] == 'MusicPlaylist') {
            final tracks = (data['track'] as List?) ?? [];
            return [
              for (final track in tracks.take(200))
                if (track is Map)
                  {
                    'title': '${track['name'] ?? ''}',
                    'artist':
                        '${(track['byArtist'] as Map?)?['name'] ?? 'Unknown'}',
                  },
            ];
          }
        } catch (_) {}
      }

      final stateMatch = RegExp(
        r'<script id="__NEXT_DATA__" type="application/json">(.+?)</script>',
      ).firstMatch(response.body);

      if (stateMatch != null) {
        try {
          final state = jsonDecode(stateMatch.group(1)!) as Map;
          final entities =
              state['props']?['pageProps']?['state']?['data']?['entity']
                  as Map?;
          final trackList = entities?['trackList'] as List?;
          if (trackList != null) {
            return [
              for (final item in trackList.take(200))
                if (item is Map && item['isAvailable'] == true)
                  {
                    'title': '${item['name'] ?? ''}',
                    'artist': '${item['artists']?.first?['name'] ?? 'Unknown'}',
                  },
            ];
          }
        } catch (_) {}
      }

      return [];
    } catch (_) {
      return [];
    }
  }

  String _batchQuery(String line) {
    final value = line.trim();
    final match = RegExp(r'^(.*?)\s+[-–—|]\s+(.*?)$').firstMatch(value);
    if (match == null) return value;
    final left = match.group(1)!.trim();
    final right = match.group(2)!.trim();
    return left.split(RegExp(r'\s+')).length <= 6 ? '$left $right' : value;
  }

  String _cleanPlaylistUrl(String input) {
    // Extract just the list= ID and rebuild a clean URL (strip si=, index, etc.)
    final m = RegExp(r'[?&]list=([a-zA-Z0-9_-]+)').firstMatch(input);
    if (m != null) {
      return 'https://www.youtube.com/playlist?list=${m.group(1)}';
    }
    return input.trim();
  }

  Future<List<BatchDownloadTask>> _parseBatchInput(String input) async {
    final value = input.trim();
    if (value.isEmpty) return [];

    if (_isPlaylistInput(value)) {
      final cleanUrl = _cleanPlaylistUrl(value);
      final idMatch = RegExp(r'[?&]list=([a-zA-Z0-9_-]+)').firstMatch(value);
      final playlistId = idMatch?.group(1) ?? '';

      // 1) Try youtube_explode first
      final tasks = <BatchDownloadTask>[];
      var index = 0;
      try {
        await for (final video in _yt.playlists.getVideos(cleanUrl).take(200)) {
          final result = InvResult(
            videoId: video.id.value,
            title: video.title,
            author: video.author,
            thumbnail: video.thumbnails.highResUrl,
            lengthSeconds: video.duration?.inSeconds ?? 0,
          );
          final task = BatchDownloadTask('playlist-$index', video.title)
            ..result = result;
          tasks.add(task);
          index++;
        }
      } catch (e) {
        debugPrint('[batch] youtube_explode playlist failed: $e');
      }

      // 2) Fallback to Invidious if empty
      if (tasks.isEmpty && playlistId.isNotEmpty) {
        debugPrint('[batch] falling back to Invidious for playlist $playlistId');
        final invResults = await invPlaylist(playlistId);
        for (var i = 0; i < invResults.length; i++) {
          final r = invResults[i];
          tasks.add(BatchDownloadTask('playlist-$i', r.title)..result = r);
        }
      }

      return tasks;
    }

    if (_isSpotifyPlaylist(value)) {
      final tracks = await _fetchSpotifyPlaylist(value);
      if (tracks.isEmpty) return [];
      return [
        for (var i = 0; i < tracks.length; i++)
          BatchDownloadTask(
            'spotify-$i',
            '${tracks[i]['artist']} - ${tracks[i]['title']}',
          ),
      ];
    }

    final lines = value
        .split(RegExp(r'[\r\n]+'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .take(200)
        .toList();
    return [
      for (var i = 0; i < lines.length; i++)
        BatchDownloadTask(
          'query-${DateTime.now().microsecondsSinceEpoch}-$i',
          _batchQuery(lines[i]),
        ),
    ];
  }

  Future<String> startBatchDownload(String input) async {
    if (input.trim().isEmpty) return 'Paste a playlist URL or song list first';
    List<BatchDownloadTask> tasks;
    try {
      tasks = await _parseBatchInput(input);
    } catch (e) {
      return 'Could not read playlist: $e';
    }
    if (tasks.isEmpty) {
      return _isPlaylistInput(input) || _isSpotifyPlaylist(input)
          ? 'Playlist has no downloadable tracks (private, empty, or blocked?)'
          : 'No songs found in the list';
    }
    if (!batchRunning && batchQueue.every((task) => task.finished)) {
      batchQueue.clear();
      batchCompleted = 0;
      batchTotal = 0;
    }
    batchQueue.addAll(tasks);
    batchTotal += tasks.length;
    batchMessage = 'Queued ${tasks.length} item${tasks.length == 1 ? '' : 's'}';
    notifyListeners();

    if (_batchWorker == null) {
      final worker = _runBatchQueue();
      _batchWorker = worker;
      worker.whenComplete(() {
        if (identical(_batchWorker, worker)) _batchWorker = null;
      });
    }
    return batchMessage!;
  }

  Future<void> _runBatchQueue() async {
    batchRunning = true;
    notifyListeners();
    try {
      while (true) {
        BatchDownloadTask? task;
        for (final candidate in batchQueue) {
          if (candidate.status == 'Queued') {
            task = candidate;
            break;
          }
        }
        if (task == null) break;
        task.status = 'Finding match';
        task.progress = 0;
        notifyListeners();
        try {
          if (task.result == null) {
            final matches = await invSearch(task.query);
            if (matches.isEmpty) {
              task.status = 'Failed';
              task.error = 'No YouTube match';
              batchCompleted++;
              notifyListeners();
              continue;
            }
            task.result = matches.first;
          }
          final result = task.result!;
          task.status = 'Downloading';
          notifyListeners();
          final error = await downloadFromInvidious(result, (progress) {
            task!.progress = progress.clamp(0, 1).toDouble();
            notifyListeners();
          });
          if (error.isEmpty) {
            task.status = 'Complete';
          } else if (error == 'Already in your library') {
            task.status = 'Skipped';
            task.error = error;
          } else {
            task.status = 'Failed';
            task.error = error;
          }
        } catch (e) {
          task.status = 'Failed';
          task.error = '$e';
        }
        batchCompleted++;
        notifyListeners();
      }
    } finally {
      batchRunning = false;
      batchMessage = 'Batch finished: $batchCompleted of $batchTotal processed';
      notifyListeners();
    }
  }

  void clearBatchQueue() {
    if (batchRunning) return;
    batchQueue.clear();
    batchCompleted = 0;
    batchTotal = 0;
    batchMessage = null;
    notifyListeners();
  }

  Future<void> resetToFileTags(Song s) async {
    s.title = _cleanTitle(
      p.basenameWithoutExtension(s.path).replaceAll('_', ' ').trim(),
    );
    s.artist = 'Unknown artist';
    final parts = s.title.split(' - ');
    if (parts.length > 1) {
      s.artist = parts.first.trim();
      s.title = parts.sublist(1).join(' - ').trim();
    }
    await _applyTags(s);
    s.lyrics = null;
    s.syncedLyrics = null;
    await cache.removeLyrics(s.id);
    s.art = null;
    save();
    notifyListeners();
    _enrich(s).then((_) {
      save();
      notifyListeners();
    });
  }

  Future<void> editSongInfo(Song s, String newTitle, String newArtist) async {
    s.title = newTitle.trim().isEmpty ? s.title : newTitle.trim();
    s.artist = newArtist.trim().isEmpty ? s.artist : newArtist.trim();
    if (s.art != null) {
      try {
        await File(s.art!).delete();
      } catch (_) {}
      s.art = null;
    }
    s.lyrics = null;
    s.syncedLyrics = null;
    await cache.removeLyrics(s.id);
    save();
    notifyListeners();
    _enrich(s).then((_) {
      save();
      notifyListeners();
    });
  }

  Future<int> _import(List<MapEntry<String, String>> items, bool own) async {
    final dir = Directory(
      p.join((await getApplicationDocumentsDirectory()).path, 'music'),
    );
    await dir.create(recursive: true);
    var n = 0;
    for (var i = 0; i < items.length; i++) {
      busy = 'Adding ${i + 1} of ${items.length}…';
      notifyListeners();
      await Future.delayed(Duration.zero);
      final src = items[i].key;
      if (!own && songs.any((s) => s.path == src)) continue;
      final id = '${DateTime.now().microsecondsSinceEpoch}$i';
      var path = src;
      if (own) {
        path = p.join(dir.path, '$id${p.extension(src)}');
        await File(src).copy(path);
      }
      var title = p
          .basenameWithoutExtension(items[i].value)
          .replaceAll('_', ' ')
          .trim();
      title = title
          .replaceAll(
            RegExp(
              r'\s*\(?(mp3\.pm|SpotiDownloader\.com|ytmp3\.cc|y2mate|tubidy|mp3juice|320kbps|fakaza|skull|beemp3s?|downloadming|djjohal|songspk|pagalworld|mrjatt|mp3paw|audiomack\.com|soundcloud\.com)\)?\s*',
              caseSensitive: false,
            ),
            '',
          )
          .trim();
      title = _cleanTitle(title);
      var artist = 'Unknown artist';
      final parts = title.split(' - ');
      if (parts.length > 1) {
        final candidate = parts.first.trim();
        if (candidate.split(RegExp(r'\s+')).length <= 4) {
          artist = candidate;
          title = parts.sublist(1).join(' - ').trim();
        }
      }
      final s = Song(id, title, artist, path, own: own);
      await _applyTags(s);
      songs.insert(0, s);
      n++;
    }
    busy = null;
    touch();
    return n;
  }

  Future<String> addPicked() async {
    final res = await FilePicker.platform.pickFiles(
      type: FileType.audio,
      allowMultiple: true,
    );
    if (res == null) return '';
    final items = <MapEntry<String, String>>[
      for (final f in res.files)
        if (f.path != null) MapEntry(f.path!, f.name),
    ];
    final n = await _import(items, true);
    return 'Added $n song${n == 1 ? '' : 's'}';
  }

  Future<String> scanFolder() async {
    final ok =
        (await Permission.audio.request()).isGranted ||
        (await Permission.storage.request()).isGranted;
    if (!ok) {
      openAppSettings();
      return 'Allow "Music and audio" access for SoundWave, then try again';
    }
    final dir = await FilePicker.platform.getDirectoryPath();
    if (dir == null) return '';
    if (!folders.contains(dir)) folders.add(dir);
    return _rescan([dir]);
  }

  Future<String> rescan() => folders.isEmpty
      ? Future.value('No folders yet. Use "Scan a folder" first.')
      : _rescan(folders);

  Future<String> _rescan(List<String> dirs) async {
    busy = 'Looking for music…';
    notifyListeners();
    final found = <MapEntry<String, String>>[];
    for (final d in dirs) {
      try {
        await for (final e in Directory(
          d,
        ).list(recursive: true, followLinks: false).handleError((_) {})) {
          if (e is File && _exts.contains(p.extension(e.path).toLowerCase())) {
            found.add(MapEntry(e.path, p.basename(e.path)));
          }
        }
      } catch (_) {}
    }
    found.removeWhere((e) => songs.any((s) => s.path == e.key));
    if (found.isEmpty) {
      busy = null;
      touch();
      return 'No new songs found';
    }
    final n = await _import(found, false);
    return 'Added $n song${n == 1 ? '' : 's'}';
  }

  Future<void> remove(Song s) async {
    final i = player.currentIndex;
    if (i != null && i < queue.length && queue[i].id == s.id)
      await player.stop();
    try {
      if (s.own) await File(s.path).delete();
      if (s.art != null) await File(s.art!).delete();
      await cache.remove(s.id);
    } catch (_) {}
    songs.removeWhere((x) => x.id == s.id);
    liked.remove(s.id);
    recentIds.remove(s.id);
    for (final l in lists) {
      l.ids.remove(s.id);
    }
    touch();
  }

  Future<void> play(List<Song> list, int i) async {
    queue = list;
    final s = list[i];
    final artMissing = s.art == null || !await LocalCache.validFile(s.art);
    if (s.artist == 'Unknown artist' ||
        artMissing ||
        (s.lyrics == null && s.syncedLyrics == null)) {
      _enrich(s).then((_) async {
        save();
        notifyListeners();
        await _refreshCurrentMediaItem();
      });
    }
    final playedId = list[i].id;
    recentIds.remove(playedId);
    recentIds.insert(0, playedId);
    if (recentIds.length > 10) recentIds = recentIds.sublist(0, 10);
    notifyListeners();
    try {
      await player.setAudioSource(
        ConcatenatingAudioSource(
          children: [
            for (final s in list)
              AudioSource.file(
                s.path,
                tag: MediaItem(
                  id: s.id,
                  title: s.title,
                  artist: s.artist,
                  artUri: s.art != null ? Uri.file(s.art!) : null,
                  duration: s.dur > 0 ? Duration(milliseconds: s.dur) : null,
                ),
              ),
          ],
        ),
        initialIndex: i,
      );
      player.setLoopMode(loop);
      player.setShuffleModeEnabled(shuffle);
      player.setSpeed(speed);
      player.play();
    } catch (_) {}
    player.durationStream
        .firstWhere((d) => d != null && d.inMilliseconds > 0)
        .then((d) {
          final idx = player.currentIndex;
          if (idx != null && idx < queue.length && queue[idx].dur == 0) {
            queue[idx].dur = d!.inMilliseconds;
            save();
            notifyListeners();
          }
        })
        .catchError((_) {});
  }

  Future<void> _refreshCurrentMediaItem() async {
    try {
      final idx = player.currentIndex;
      if (idx == null || idx >= queue.length) return;
      final pos = player.position;
      final wasPlaying = player.playing;
      await player.setAudioSource(
        ConcatenatingAudioSource(
          children: [
            for (final s in queue)
              AudioSource.file(
                s.path,
                tag: MediaItem(
                  id: s.id,
                  title: s.title,
                  artist: s.artist,
                  artUri: s.art != null ? Uri.file(s.art!) : null,
                  duration: s.dur > 0 ? Duration(milliseconds: s.dur) : null,
                ),
              ),
          ],
        ),
        initialIndex: idx,
        initialPosition: pos,
      );
      if (wasPlaying) player.play();
    } catch (_) {}
  }

  void toggleShuffle() {
    shuffle = !shuffle;
    player.setShuffleModeEnabled(shuffle);
    notifyListeners();
  }

  void cycleLoop() {
    loop = loop == LoopMode.off
        ? LoopMode.all
        : (loop == LoopMode.all ? LoopMode.one : LoopMode.off);
    player.setLoopMode(loop);
    notifyListeners();
  }

  void setSpeed(double v) {
    speed = v;
    player.setSpeed(v);
    notifyListeners();
  }

  void setSleep(int? mins) {
    _sleep?.cancel();
    sleepAt = null;
    if (mins != null) {
      sleepAt = DateTime.now().add(Duration(minutes: mins));
      _sleep = Timer(Duration(minutes: mins), () {
        player.pause();
        sleepAt = null;
        notifyListeners();
      });
    }
    notifyListeners();
  }
}

Color _col(String s) {
  var h = 0;
  for (final r in s.runes) {
    h = (h * 31 + r) % 360;
  }
  return HSLColor.fromAHSL(1, h.toDouble(), .55, .35).toColor();
}

String fmtD(Duration d) =>
    '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

void snack(BuildContext c, String m) =>
    ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(m)));

Future<String?> askName(BuildContext c, String title, [String init = '']) {
  final ctl = TextEditingController(text: init);
  return showDialog<String>(
    context: c,
    builder: (d) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: ctl,
        autofocus: true,
        decoration: const InputDecoration(hintText: 'Name'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(d),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(d, ctl.text.trim()),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}

void addToPlaylist(BuildContext c, Song s) {
  _showSheet(
    context: c,
    backgroundColor: swt.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (d) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 12),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          ListView(
            shrinkWrap: true,
            children: [
              ListTile(
                leading: const Icon(Icons.add),
                title: const Text('New playlist'),
                onTap: () async {
                  Navigator.pop(d);
                  final n = await askName(c, 'New playlist');
                  if (n != null && n.isNotEmpty) {
                    store.newList(n, add: s.id);
                    if (c.mounted) snack(c, 'Added to $n');
                  }
                },
              ),
              for (final l in store.lists)
                ListTile(
                  leading: const Icon(Icons.queue_music),
                  title: Text(l.name),
                  onTap: () {
                    store.addTo(l, s.id);
                    Navigator.pop(d);
                    snack(c, 'Added to ${l.name}');
                  },
                ),
            ],
          ),
        ],
      ),
    ),
  );
}

void pickSpeed(BuildContext c) {
  _showSheet(
    context: c,
    backgroundColor: swt.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (d) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 12),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          ListView(
            shrinkWrap: true,
            children: [
              for (final v in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
                ListTile(
                  title: Text('${v}x'),
                  trailing: store.speed == v
                      ? Icon(Icons.check, color: green)
                      : null,
                  onTap: () {
                    store.setSpeed(v);
                    Navigator.pop(d);
                  },
                ),
            ],
          ),
        ],
      ),
    ),
  );
}

void pickSleep(BuildContext c) {
  _showSheet(
    context: c,
    backgroundColor: swt.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (d) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 12),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          ListView(
            shrinkWrap: true,
            children: [
              for (final m in <int?>[null, 5, 15, 30, 45, 60])
                ListTile(
                  title: Text(m == null ? 'Off' : '$m minutes'),
                  onTap: () {
                    store.setSleep(m);
                    Navigator.pop(d);
                  },
                ),
            ],
          ),
        ],
      ),
    ),
  );
}

class Art extends StatelessWidget {
  final Song s;
  final double size, radius;
  final bool useHero;
  const Art(this.s, this.size, {super.key, this.radius = 6, this.useHero = false});
  @override
  Widget build(BuildContext context) {
    final ph = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: swt.surface2,
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Icon(
        Icons.music_note,
        color: swt.onSurface2,
        size: size * .5,
      ),
    );
    final a = s.art;
    Widget img = a == null
        ? ph
        : ClipRRect(
            borderRadius: BorderRadius.circular(radius),
            child: Image.file(
              File(a),
              width: size,
              height: size,
              fit: BoxFit.cover,
              cacheWidth: (size * 2).round(),
              gaplessPlayback: true,
              errorBuilder: (_, __, ___) => ph,
            ),
          );
    if (useHero) {
      return Hero(tag: 'album_art_${s.id}', child: img);
    }
    return img;
  }
}

Future<void> editSongInfo(BuildContext context, Song s) async {
  // Pre-fill, but leave "Unknown artist" blank so user can type immediately
  final titleCtl = TextEditingController(text: s.title);
  final artistCtl = TextEditingController(
    text: s.artist == 'Unknown artist' ? '' : s.artist,
  );
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (d) => AlertDialog(
      title: const Text('Edit info'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: titleCtl,
            decoration: const InputDecoration(labelText: 'Title'),
            autofocus: true,
            textCapitalization: TextCapitalization.words,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: artistCtl,
            decoration: const InputDecoration(
              labelText: 'Artist',
              hintText: 'Artist name',
            ),
            textCapitalization: TextCapitalization.words,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(d, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(d, true),
          child: const Text('Save'),
        ),
      ],
    ),
  );
  final newTitle = titleCtl.text;
  final newArtist = artistCtl.text;
  titleCtl.dispose();
  artistCtl.dispose();
  if (confirmed == true) {
    await store.editSongInfo(s, newTitle, newArtist);
  }
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> with TickerProviderStateMixin {
  int tab = 0;
  String q = '';
  String? openPl;

  Future<void> _run(Future<String> f) async {
    final m = await f;
    if (m.isNotEmpty && mounted) snack(context, m);
  }

  Widget _tile(List<Song> list, int i, String? cur, Playlist? pl) {
    final s = list[i];
    final on = s.id == cur, lk = store.liked.contains(s.id);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      leading: Stack(
        clipBehavior: Clip.none,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Art(s, 56, useHero: true),
          ),
          if (s.tagsBad)
            Positioned(
              right: -4,
              bottom: -4,
              child: GestureDetector(
                onTap: () => snack(
                  context,
                  '⚠ Unknown artist — tap ⋮ › Edit info to fix the title & artist',
                ),
                child: Container(
                  padding: const EdgeInsets.all(2),
                  decoration: BoxDecoration(
                    color: swt.bg,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.warning_amber_rounded,
                    size: 16,
                    color: Colors.orange,
                  ),
                ),
              ),
            ),
        ],
      ),
      title: Text(
        s.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: on ? green : Colors.white,
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: Text(s.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (s.dur > 0)
            Text(
              fmtD(Duration(milliseconds: s.dur)),
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
          AnimatedScale(
            scale: lk ? 1.2 : 1.0,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutBack,
            child: IconButton(
              icon: AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                transitionBuilder: (child, anim) => ScaleTransition(scale: anim, child: child),
                child: Icon(
                  lk ? Icons.favorite : Icons.favorite_border,
                  key: ValueKey(lk),
                  color: lk ? green : Colors.white54,
                ),
              ),
              onPressed: () => store.like(s.id),
            ),
          ),
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'pl') {
                addToPlaylist(context, s);
              } else if (v == 'edit') {
                await editSongInfo(context, s);
              } else if (v == 'reset') {
                await store.resetToFileTags(s);
                if (context.mounted)
                  snack(context, 'Reset — re-fetching info…');
              } else if (pl != null) {
                pl.ids.remove(s.id);
                store.touch();
              } else {
                store.remove(s);
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(value: 'pl', child: Text('Add to playlist')),
              const PopupMenuItem(value: 'edit', child: Text('Edit info')),
              const PopupMenuItem(
                value: 'reset',
                child: Text('Reset to file tags'),
              ),
              PopupMenuItem(
                value: 'rm',
                child: Text(
                  pl != null
                      ? 'Remove from this playlist'
                      : 'Remove from library',
                ),
              ),
            ],
          ),
        ],
      ),
      onTap: () => on
          ? (player.playing ? player.pause() : player.play())
          : store.play(list, i),
    );
  }

  Widget _songPage({
    required String title,
    required List<Song> list,
    String? cur,
    bool search = false,
    Playlist? pl,
    Widget? back,
    Widget? menu,
    String empty = '',
    Widget? body,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Material(
          color: swt.bg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 12, 8, 4),
                child: Row(
                  children: [
                    if (back != null) back else const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    if (menu != null) menu,
                  ],
                ),
              ),
              if (search)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: TextField(
                    onChanged: (v) => setState(() => q = v),
                    decoration: InputDecoration(
                      hintText: 'Search your songs',
                      prefixIcon: const Icon(Icons.search),
                      filled: true,
                      contentPadding: EdgeInsets.zero,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(30),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              Row(
                children: [
                  const SizedBox(width: 8),
                  IconButton.filled(
                    style: IconButton.styleFrom(
                      backgroundColor: green,
                      foregroundColor: Colors.black,
                    ),
                    iconSize: 30,
                    icon: const Icon(Icons.play_arrow),
                    onPressed: list.isEmpty ? null : () => store.play(list, 0),
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.shuffle,
                      color: store.shuffle ? green : Colors.white70,
                    ),
                    onPressed: store.toggleShuffle,
                  ),
                  const Spacer(),
                  Padding(
                    padding: const EdgeInsets.only(right: 16),
                    child: Text(
                      '${list.length} songs',
                      style: TextStyle(color: swt.onSurface2),
                    ),
                  ),
                ],
              ),
              const Divider(height: 1, color: Colors.white12),
            ],
          ),
        ),
        Expanded(
          child:
              body ??
              (list.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          empty,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: swt.onSurface2),
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemCount: list.length,
                      itemBuilder: (c, i) => _tile(list, i, cur, pl),
                    )),
        ),
      ],
    );
  }

  Widget _libMenu() => PopupMenuButton<String>(
    icon: const Icon(Icons.add_circle_outline, size: 28),
    onSelected: (v) {
      if (v == 'add') {
        _run(store.addPicked());
      } else if (v == 'scan') {
        _run(store.scanFolder());
      } else if (v == 'rescan') {
        _run(store.rescan());
      } else if (v == 'tags') {
        _run(store.refreshTags());
      } else if (v == 'enrich') {
        _run(store.reenrichAll());
      } else if (v == 'batch') {
        _openBatchImport();
      } else if (v == 'theme') {
        _openThemePicker();
      }
    },
    itemBuilder: (_) => const [
      PopupMenuItem(value: 'add', child: Text('Add songs')),
      PopupMenuItem(value: 'batch', child: Text('Import playlist or batch')),
      PopupMenuItem(value: 'scan', child: Text('Scan a folder')),
      PopupMenuItem(value: 'rescan', child: Text('Rescan saved folders')),
      PopupMenuItem(value: 'tags', child: Text('Refresh album art & tags')),
      PopupMenuItem(value: 'enrich', child: Text('Refresh lyrics & artist')),
    ],
  );

  void _openThemePicker() {
    _showSheet(
      context: context,
      backgroundColor: swt.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => ListenableBuilder(
        listenable: themeNotifier,
        builder: (ctx, __) => Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40, height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text('Choose theme', style: TextStyle(
                fontSize: 20, fontWeight: FontWeight.w800,
                color: swt.onSurface,
              )),
              const SizedBox(height: 4),
              Text('Affects colors, surfaces, and feel across the whole app',
                style: TextStyle(color: swt.onSurface2, fontSize: 13)),
              const SizedBox(height: 16),
              for (final entry in [
                (AppTheme.living, '🎨', 'Living Color',
                  'Dynamic — shifts with your album art. Every song paints the app.'),
                (AppTheme.retro,  '🎷', 'Retro Warmth',
                  'Vinyl vibes. Warm ambers, grain texture, analog feel.'),
                (AppTheme.glass,  '✦',  'Dark Glass',
                  'AMOLED black. Frosted cards. Neon violet accents.'),
              ])
                _ThemeTile(
                  emoji: entry.$2,
                  name: entry.$3,
                  desc: entry.$4,
                  selected: themeNotifier.current == entry.$1,
                  accentColor: entry.$1 == AppTheme.living
                    ? _livingBase.withAccent(const Color(0xFF1DB954)).accent
                    : entry.$1 == AppTheme.retro ? _retroTheme.accent : _glassTheme.accent,
                  onTap: () {
                    themeNotifier.setTheme(entry.$1);
                    Navigator.pop(ctx);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _openBatchImport() {
    _showSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: swt.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => const _BatchImportSheet(),
    );
  }

  void _openSearch() {
    _showSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: swt.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => const _SearchSheet(),
    );
  }

  Widget _batchProgress() {
    if (store.batchQueue.isEmpty) return const SizedBox.shrink();
    final done = store.batchCompleted;
    final total = store.batchTotal;
    final active = store.batchQueue.where(
      (task) => task.status == 'Finding match' || task.status == 'Downloading',
    );
    final current = active.isNotEmpty ? active.first : store.batchQueue.last;
    final overall = total == 0 ? 0.0 : done / total;
    return Card(
      color: swt.surface,
      elevation: 3,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.queue_music, color: green),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    store.batchRunning ? 'Batch downloads' : 'Batch complete',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                Text(
                  '$done/$total',
                  style: const TextStyle(color: Colors.white54),
                ),
                if (!store.batchRunning)
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: store.clearBatchQueue,
                  ),
              ],
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(value: store.batchRunning ? overall : 1),
            const SizedBox(height: 6),
            Text(
              store.batchRunning
                  ? '${current.status}: ${current.query}'
                  : (store.batchMessage ?? 'Finished'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
            if (store.batchRunning && current.status == 'Downloading')
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: LinearProgressIndicator(value: current.progress),
              ),
          ],
        ),
      ),
    );
  }

  Widget _home(String? cur) {
    final songs = store.songs;
    final liked = songs.where((s) => store.liked.contains(s.id)).toList();
    final recent = songs.length <= 12
        ? List<Song>.from(songs.reversed)
        : songs.sublist(songs.length - 12).reversed.toList();
    final h = DateTime.now().hour;
    final greet = h < 12
        ? 'Good morning'
        : h < 18
            ? 'Good afternoon'
            : 'Good evening';

    Widget sectionTitle(String t, {VoidCallback? onSeeAll}) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(4, 20, 4, 10),
        child: Row(
          children: [
            Expanded(
              child: Text(
                t,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                ),
              ),
            ),
            if (onSeeAll != null)
              GestureDetector(
                onTap: onSeeAll,
                child: Text(
                  'See all',
                  style: TextStyle(
                    color: swt.accent,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
          ],
        ),
      );
    }

    Widget shortcut({
      required IconData icon,
      required String label,
      required Color color,
      required VoidCallback onTap,
      String? subtitle,
    }) {
      return Expanded(
        child: Material(
          color: swt.surface2,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
              child: Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: color.withOpacity(0.18),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(icon, color: color, size: 22),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 14,
                          ),
                        ),
                        if (subtitle != null)
                          Text(
                            subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: swt.onSurface2,
                              fontSize: 11,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (songs.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 40),
        children: [
          Text(
            greet,
            style: const TextStyle(
              fontSize: 28,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.5,
            ),
          ),
          const SizedBox(height: 28),
          Container(
            padding: const EdgeInsets.all(28),
            decoration: BoxDecoration(
              color: swt.surface,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              children: [
                Icon(Icons.library_music_outlined,
                    size: 48, color: swt.onSurface2),
                const SizedBox(height: 16),
                const Text(
                  'Your library is empty',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Search YouTube, import a playlist, or scan a folder to get started.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: swt.onSurface2, height: 1.4),
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: swt.accent,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 20, vertical: 12),
                  ),
                  onPressed: _openSearch,
                  icon: const Icon(Icons.search, size: 20),
                  label: const Text('Find music'),
                ),
              ],
            ),
          ),
        ],
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        Text(
          greet,
          style: const TextStyle(
            fontSize: 28,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.5,
          ),
        ),
        const SizedBox(height: 16),
        GestureDetector(
          onTap: _openSearch,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
            decoration: BoxDecoration(
              color: swt.surface2,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Row(
              children: [
                Icon(Icons.search, color: swt.onSurface2, size: 22),
                const SizedBox(width: 10),
                Text(
                  'Search & download',
                  style: TextStyle(color: swt.onSurface2, fontSize: 15),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        _batchProgress(),
        const SizedBox(height: 8),
        Row(
          children: [
            shortcut(
              icon: Icons.favorite,
              label: 'Liked',
              subtitle: '${liked.length} songs',
              color: const Color(0xFF1ED760),
              onTap: () => setState(() => tab = 3),
            ),
            const SizedBox(width: 10),
            shortcut(
              icon: Icons.library_music,
              label: 'Library',
              subtitle: '${songs.length} songs',
              color: const Color(0xFF3D91F4),
              onTap: () => setState(() => tab = 1),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            shortcut(
              icon: Icons.queue_music,
              label: 'Playlists',
              subtitle: '${store.lists.length} lists',
              color: const Color(0xFFB24BF3),
              onTap: () => setState(() => tab = 2),
            ),
            const SizedBox(width: 10),
            shortcut(
              icon: Icons.shuffle,
              label: 'Shuffle all',
              subtitle: 'Play everything',
              color: const Color(0xFFE91429),
              onTap: () {
                if (songs.isEmpty) return;
                store.play(songs, 0);
                if (!store.shuffle) store.toggleShuffle();
              },
            ),
          ],
        ),
        if (recent.isNotEmpty) ...[
          sectionTitle('Recently added', onSeeAll: () => setState(() => tab = 1)),
          SizedBox(
            height: 170,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: recent.length,
              separatorBuilder: (_, __) => const SizedBox(width: 12),
              itemBuilder: (_, i) {
                final s = recent[i];
                final on = s.id == cur;
                return GestureDetector(
                  onTap: () {
                    final idx = songs.indexWhere((x) => x.id == s.id);
                    if (idx >= 0) store.play(songs, idx);
                  },
                  child: SizedBox(
                    width: 120,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Art(s, 120, useHero: false),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          s.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 13,
                            color: on ? swt.accent : swt.onSurface,
                          ),
                        ),
                        Text(
                          s.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: swt.onSurface2,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
        sectionTitle('Your songs', onSeeAll: () => setState(() => tab = 1)),
        for (var i = 0; i < min(8, songs.length); i++)
          _tile(songs, i, cur, null),
      ],
    );
  }

  Widget _playlists() {
    final ls = store.lists;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Playlists',
                  style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800),
                ),
              ),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: green,
                  foregroundColor: Colors.black,
                ),
                onPressed: () async {
                  final n = await askName(context, 'New playlist');
                  if (n != null && n.isNotEmpty) store.newList(n);
                },
                icon: const Icon(Icons.add),
                label: const Text('New'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ls.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'Create a playlist, then use the ⋮ menu on any song to add it.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white54),
                    ),
                  ),
                )
              : ListView.builder(
                  itemCount: ls.length,
                  itemBuilder: (context, index) {
                    final l = ls[index];
                    return ListTile(
                      leading: Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: _col(l.name),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Icon(
                          Icons.queue_music,
                          color: Colors.white70,
                        ),
                      ),
                      title: Text(
                        l.name,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text('${l.ids.length} songs'),
                      onTap: () => setState(() => openPl = l.id),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _plDetail(String? cur) {
    final idx = store.lists.indexWhere((x) => x.id == openPl);
    if (idx < 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => openPl = null);
      });
      return const SizedBox.shrink();
    }
    final pl = store.lists[idx];
    final songs = pl.ids.map(store.byId).whereType<Song>().toList();
    return _songPage(
      title: pl.name,
      list: songs,
      cur: cur,
      pl: pl,
      back: IconButton(
        icon: const Icon(Icons.arrow_back),
        onPressed: () => setState(() => openPl = null),
      ),
      menu: PopupMenuButton<String>(
        onSelected: (v) async {
          if (v == 'ren') {
            final n = await askName(context, 'Rename playlist', pl.name);
            if (n != null && n.isNotEmpty) {
              pl.name = n;
              store.touch();
            }
          } else if (v == 'del') {
            store.lists.remove(pl);
            store.touch();
            setState(() => openPl = null);
          }
        },
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'ren', child: Text('Rename')),
          PopupMenuItem(value: 'del', child: Text('Delete playlist')),
        ],
      ),
      empty: 'This playlist is empty. Use ⋮ on a song, then "Add to playlist".',
    );
  }

  Widget _libraryBody(String? cur) {
    final allSongs = store.songs;
    final k = q.toLowerCase();
    final filtered = q.isEmpty
        ? allSongs
        : allSongs
              .where((s) => '${s.title} ${s.artist}'.toLowerCase().contains(k))
              .toList();
    if (filtered.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Tap + to add songs or scan a folder',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white54),
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: filtered.length,
      cacheExtent: 600,
      itemBuilder: (c, i) {
        return _StaggeredListItem(
          index: i,
          child: _tile(filtered, i, cur, null),
        );
      },
    );
  }

  Widget _page(String? cur) {
    switch (tab) {
      case 0:
        return _home(cur);
      case 1:
        final k = q.toLowerCase();
        final displayList = q.isEmpty
            ? store.songs
            : store.songs
                  .where(
                    (s) => '${s.title} ${s.artist}'.toLowerCase().contains(k),
                  )
                  .toList();
        return _songPage(
          title: 'Your Library',
          list: displayList,
          cur: cur,
          search: true,
          menu: _libMenu(),
          empty: 'Nothing here yet — search, import a playlist, or scan a folder.',
          body: _libraryBody(cur),
        );
      case 2:
        return openPl == null ? _playlists() : _plDetail(cur);
      default:
        return _songPage(
          title: 'Liked Songs',
          list: store.songs.where((s) => store.liked.contains(s.id)).toList(),
          cur: cur,
          empty: 'Songs you heart will show up here.',
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        if (!store.ready)
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        return PopScope(
          canPop: tab == 0 && openPl == null,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            setState(() {
              if (openPl != null) {
                openPl = null;
              } else {
                tab = 0;
              }
            });
          },
          child: Scaffold(
            body: SafeArea(
              child: Column(
                children: [
                  if (store.busy != null)
                    ListenableBuilder(
                      listenable: themeNotifier,
                      builder: (_, __) => Container(
                        width: double.infinity,
                        color: swt.accent,
                        padding: const EdgeInsets.all(8),
                        child: Text(
                          store.busy!,
                          style: TextStyle(
                            color: swt.bg,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  if (store.updateUrl != null)
                    Material(
                      color: swt.surface2,
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.system_update, color: green),
                        title: Text(
                          store.updating
                              ? 'Downloading update…'
                              : 'Update available (${store.updateTag})',
                        ),
                        subtitle: store.updating
                            ? LinearProgressIndicator(value: store.updatePct)
                            : null,
                        trailing: store.updating
                            ? null
                            : FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor: green,
                                  foregroundColor: Colors.black,
                                ),
                                onPressed: () => _run(store.installUpdate()),
                                child: const Text('Update'),
                              ),
                      ),
                    ),
                  Expanded(
                    child: StreamBuilder<int?>(
                      stream: player.currentIndexStream,
                      builder: (c, sn) {
                        final i = sn.data;
                        final cur = (i != null && i < store.queue.length)
                            ? store.queue[i].id
                            : null;
                        return _page(cur);
                      },
                    ),
                  ),
                  const MiniPlayer(),
                ],
              ),
            ),
            bottomNavigationBar: NavigationBar(
              selectedIndex: tab,
              onDestinationSelected: (i) => setState(() {
                tab = i;
                openPl = null;
                q = '';
              }),
              destinations: const [
                NavigationDestination(
                  icon: Icon(Icons.home_outlined),
                  selectedIcon: Icon(Icons.home),
                  label: 'Home',
                ),
                NavigationDestination(
                  icon: Icon(Icons.library_music_outlined),
                  selectedIcon: Icon(Icons.library_music),
                  label: 'Library',
                ),
                NavigationDestination(
                  icon: Icon(Icons.queue_music_outlined),
                  selectedIcon: Icon(Icons.queue_music),
                  label: 'Playlists',
                ),
                NavigationDestination(
                  icon: Icon(Icons.favorite_border),
                  selectedIcon: Icon(Icons.favorite),
                  label: 'Liked',
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _StaggeredListItem extends StatefulWidget {
  final int index;
  final Widget child;
  const _StaggeredListItem({required this.index, required this.child});
  @override
  State<_StaggeredListItem> createState() => _StaggeredListItemState();
}

class _StaggeredListItemState extends State<_StaggeredListItem>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fadeAnimation;
  late final Animation<Offset> _slideAnimation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
    );
    _fadeAnimation = CurvedAnimation(parent: _controller, curve: Curves.easeOut);
    _slideAnimation = Tween<Offset>(
      begin: const Offset(0, 0.1),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOut));

    Future.delayed(Duration(milliseconds: min(widget.index * 30, 300)), () {
      if (mounted) _controller.forward();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _fadeAnimation,
      child: SlideTransition(position: _slideAnimation, child: widget.child),
    );
  }
}

class _BatchImportSheet extends StatefulWidget {
  const _BatchImportSheet();
  @override
  State<_BatchImportSheet> createState() => _BatchImportSheetState();
}

class _BatchImportSheetState extends State<_BatchImportSheet> {
  final _ctl = TextEditingController();
  bool _loading = false;
  String _error = '';

  Future<void> _queue() async {
    final input = _ctl.text.trim();
    if (input.isEmpty) return;
    setState(() {
      _loading = true;
      _error = '';
    });
    final message = await store.startBatchDownload(input);
    if (!mounted) return;
    setState(() => _loading = false);
    if (store.batchQueue.isNotEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
      Navigator.pop(context);
    } else {
      setState(() => _error = message);
    }
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 12, 20, bottom + 20),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white24,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            const Text(
              'Import playlist or batch',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            const Text(
              'Paste a public YouTube or Spotify playlist URL, or one song per line. '
              'Use “Artist - Title” for the best metadata match.',
              style: TextStyle(color: Colors.white70),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _ctl,
              autofocus: true,
              minLines: 4,
              maxLines: 12,
              keyboardType: TextInputType.multiline,
              decoration: InputDecoration(
                hintText: 'https://www.youtube.com/playlist?list=…\nhttps://open.spotify.com/playlist/…\n\nArtist - Song title\nAnother artist - Another song',
                filled: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(_error, style: const TextStyle(color: Colors.redAccent)),
            ],
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _loading ? null : _queue,
                icon: _loading
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.playlist_add),
                label: Text(_loading ? 'Reading playlist…' : 'Queue downloads'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchSheet extends StatefulWidget {
  const _SearchSheet();
  @override
  State<_SearchSheet> createState() => _SearchSheetState();
}

class _SearchSheetState extends State<_SearchSheet> {
  final _ctl = TextEditingController();
  List<InvResult> _results = [];
  bool _searching = false;
  String _searchErr = '';
  final Map<String, double?> _dl = {};

  Future<void> _search() async {
    final q = _ctl.text.trim();
    if (q.isEmpty) return;
    setState(() {
      _searching = true;
      _searchErr = '';
      _results = [];
    });
    try {
      final res = await invSearch(q);
      if (!mounted) return;
      setState(() {
        _searching = false;
        _results = res;
        if (res.isEmpty) _searchErr = 'No results found';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searchErr = 'Error: $e';
      });
    }
  }

  Future<void> _download(InvResult r) async {
    if (_dl[r.videoId] != null) return;
    setState(() => _dl[r.videoId] = 0);
    final err = await store.downloadFromInvidious(r, (pct) {
      if (_dl[r.videoId] == -1) return;
      if (mounted &&
          (_dl[r.videoId] == null ||
              (pct - (_dl[r.videoId] ?? 0)).abs() >= .01)) {
        setState(() => _dl[r.videoId] = pct);
      }
    });
    if (!mounted) return;
    if (err.isNotEmpty) {
      setState(() => _dl.remove(r.videoId));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
    } else {
      setState(() => _dl[r.videoId] = -1);
    }
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      minChildSize: 0.5,
      builder: (_, sc) => Column(
        children: [
          const SizedBox(height: 12),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ctl,
                    autofocus: true,
                    onSubmitted: (_) => _search(),
                    decoration: InputDecoration(
                      hintText: 'Search for music…',
                      prefixIcon: const Icon(Icons.search),
                      filled: true,
                      contentPadding: EdgeInsets.zero,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(30),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: green,
                    foregroundColor: Colors.black,
                  ),
                  onPressed: _searching ? null : _search,
                  child: const Text('Search'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          if (_searching)
            Padding(
              padding: const EdgeInsets.all(24),
              child: CircularProgressIndicator(color: green),
            ),
          if (_searchErr.isNotEmpty)
            Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                _searchErr,
                style: const TextStyle(color: Colors.white54),
              ),
            ),
          Expanded(
            child: ListView.builder(
              controller: sc,
              itemCount: _results.length,
              itemBuilder: (c, i) {
                final r = _results[i];
                final prog = _dl[r.videoId];
                final done = prog == -1;
                final downloading = prog != null && prog >= 0;
                final dur = r.lengthSeconds > 0
                    ? fmtD(Duration(seconds: r.lengthSeconds))
                    : '';
                return ListTile(
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: r.thumbnail.isNotEmpty
                        ? Image.network(
                            r.thumbnail,
                            width: 56,
                            height: 42,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => Container(
                              width: 56,
                              height: 42,
                              color: swt.surface2,
                            ),
                          )
                        : Container(
                            width: 56,
                            height: 42,
                            color: swt.surface2,
                          ),
                  ),
                  title: Text(
                    r.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: Text(
                    '${r.author}${dur.isNotEmpty ? ' · $dur' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12, color: Colors.white54),
                  ),
                  trailing: done
                      ? Icon(Icons.check_circle, color: green)
                      : downloading
                      ? SizedBox(
                          width: 48,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              SizedBox(
                                width: 28,
                                height: 28,
                                child: CircularProgressIndicator(
                                  value: prog == 0 ? null : prog,
                                  strokeWidth: 3,
                                  color: green,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                prog != null && prog > 0
                                    ? '${(prog * 100).toInt()}%'
                                    : 'Loading…',
                                style: const TextStyle(
                                  fontSize: 8,
                                  color: Colors.white54,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ],
                          ),
                        )
                      : IconButton(
                          icon: Icon(
                            Icons.download_outlined,
                            color: green,
                          ),
                          onPressed: () => _download(r),
                        ),
                  onTap: downloading || done ? null : () => _download(r),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => StreamBuilder<int?>(
        stream: player.currentIndexStream,
        builder: (c, snap) {
          final i = snap.data;
          if (i == null || i >= store.queue.length)
            return const SizedBox.shrink();
          final s = store.queue[i];
          final lk = store.liked.contains(s.id);
          return Material(
            color: swt.surface,
            child: Container(
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: Colors.white.withOpacity(0.06))),
            ),
            padding: const EdgeInsets.fromLTRB(12, 10, 6, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => Navigator.of(context).push(
                          PageRouteBuilder(
                            pageBuilder: (context, animation, secondaryAnimation) => const NowPlaying(),
                            transitionsBuilder: (context, animation, secondaryAnimation, child) {
                              const begin = Offset(0.0, 1.0);
                              const end = Offset.zero;
                              const curve = Curves.easeOutCubic;
                              var tween = Tween(begin: begin, end: end).chain(CurveTween(curve: curve));
                              var offsetAnimation = animation.drive(tween);
                              return SlideTransition(
                                position: offsetAnimation,
                                child: FadeTransition(opacity: animation, child: child),
                              );
                            },
                            transitionDuration: const Duration(milliseconds: 380),
                          ),
                        ),
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: Art(s, 48, useHero: true),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 300),
                                transitionBuilder: (child, anim) => FadeTransition(
                                  opacity: anim,
                                  child: SlideTransition(
                                    position: Tween<Offset>(
                                      begin: const Offset(0.05, 0),
                                      end: Offset.zero,
                                    ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOut)),
                                    child: child,
                                  ),
                                ),
                                child: Column(
                                  key: ValueKey(s.id),
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      s.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      s.artist,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    IconButton(
                      icon: Icon(
                        lk ? Icons.favorite : Icons.favorite_border,
                        color: lk ? green : Colors.white70,
                      ),
                      onPressed: () => store.like(s.id),
                    ),
                    IconButton(
                      icon: const Icon(Icons.skip_previous),
                      onPressed: () => player.seekToPrevious(),
                    ),
                    StreamBuilder<PlayerState>(
                      stream: player.playerStateStream,
                      builder: (c, st) {
                        final playing = st.data?.playing ?? false;
                        return IconButton.filled(
                          style: IconButton.styleFrom(
                            backgroundColor: Colors.white,
                            foregroundColor: Colors.black,
                          ),
                          icon: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 160),
                            transitionBuilder: (child, anim) => ScaleTransition(
                              scale: Tween<double>(begin: 0.5, end: 1.0).animate(
                                CurvedAnimation(parent: anim, curve: Curves.easeOutBack),
                              ),
                              child: child,
                            ),
                            child: Icon(
                              playing ? Icons.pause : Icons.play_arrow,
                              key: ValueKey(playing),
                            ),
                          ),
                          onPressed: () =>
                              playing ? player.pause() : player.play(),
                        );
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.skip_next),
                      onPressed: () => player.seekToNext(),
                    ),
                  ],
                ),
                const SeekBar(),
              ],
            ),
            ),
          );
        },
      ),
    );
  }
}

class NowPlaying extends StatefulWidget {
  const NowPlaying({super.key});
  @override
  State<NowPlaying> createState() => _NowPlayingState();
}

class _NowPlayingState extends State<NowPlaying> with TickerProviderStateMixin {
  String? _lastArt;
  late final AnimationController _pulseController;
  late final Animation<double> _pulseAnimation;
  late final PageController _pageController;
  int _pageIndex = 0;

  @override
  void initState() {
    super.initState();
    _pageController = PageController();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2000),
    )..repeat(reverse: true);
    _pulseAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _pageController.dispose();
    _pulseController.dispose();
    super.dispose();
  }

  Future<void> _extractPalette(Song s) async {
    if (s.art == null) return;
    if (_paletteCache.containsKey(s.id)) return;
    if (_lastArt == s.art) return;
    _lastArt = s.art;
    try {
      final pg = await PaletteGenerator.fromImageProvider(
        FileImage(File(s.art!)),
        maximumColorCount: 8,
      );
      final color =
          pg.darkVibrantColor?.color ??
          pg.vibrantColor?.color ??
          pg.dominantColor?.color;
      if (color != null && mounted) {
        setState(() => _paletteCache[s.id] = color);
        themeNotifier.setDynamicAccent(color);
      }
    } catch (_) {}
  }

  Widget _buildPlayerPage(Song s, bool lk, DateTime? sleep) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 8, 28, 24),
      child: Column(
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (c, b) {
                final dimension = min(b.maxWidth, b.maxHeight);
                return Center(
                  child: StreamBuilder<PlayerState>(
                    stream: player.playerStateStream,
                    builder: (context, stateSnap) {
                      final isPlaying = stateSnap.data?.playing ?? false;
                      if (isPlaying) {
                        if (!_pulseController.isAnimating) _pulseController.repeat(reverse: true);
                      } else {
                        if (_pulseController.isAnimating) _pulseController.stop();
                      }
                      return AnimatedBuilder(
                        animation: _pulseAnimation,
                        builder: (context, child) => DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(16),
                            boxShadow: isPlaying ? [
                              BoxShadow(
                                color: swt.accent.withOpacity(0.15 + _pulseAnimation.value * 0.20),
                                blurRadius: 16 + _pulseAnimation.value * 20,
                                spreadRadius: _pulseAnimation.value * 4,
                              ),
                            ] : [],
                          ),
                          child: child,
                        ),
                        child: AnimatedSwitcher(
                          duration: const Duration(milliseconds: 500),
                          transitionBuilder: (child, anim) => FadeTransition(
                            opacity: anim,
                            child: ScaleTransition(
                              scale: Tween<double>(begin: 0.88, end: 1.0).animate(
                                CurvedAnimation(parent: anim, curve: Curves.easeOutBack),
                              ),
                              child: child,
                            ),
                          ),
                          child: Art(s, dimension, key: ValueKey(s.id), radius: 16, useHero: true),
                        ),
                      );
                    },
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 24),
          Row(
            children: [
              Expanded(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 350),
                  transitionBuilder: (child, anim) => FadeTransition(
                    opacity: anim,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0.06, 0),
                        end: Offset.zero,
                      ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
                      child: child,
                    ),
                  ),
                  child: Column(
                    key: ValueKey(s.id),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        s.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 16, color: Colors.white70),
                      ),
                    ],
                  ),
                ),
              ),
              AnimatedScale(
                scale: lk ? 1.15 : 1.0,
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOutBack,
                child: IconButton(
                  iconSize: 32,
                  icon: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 200),
                    transitionBuilder: (child, anim) => ScaleTransition(scale: anim, child: child),
                    child: Icon(
                      lk ? Icons.favorite : Icons.favorite_border,
                      key: ValueKey(lk),
                      color: lk ? green : Colors.white,
                    ),
                  ),
                  onPressed: () => store.like(s.id),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          const SeekBar(),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              IconButton(
                icon: Icon(Icons.shuffle, color: store.shuffle ? green : Colors.white70),
                onPressed: store.toggleShuffle,
              ),
              IconButton(
                iconSize: 36,
                icon: const Icon(Icons.skip_previous),
                onPressed: () => player.seekToPrevious(),
              ),
              StreamBuilder<PlayerState>(
                stream: player.playerStateStream,
                builder: (c, st) {
                  final playing = st.data?.playing ?? false;
                  return AnimatedContainer(
                    duration: const Duration(milliseconds: 150),
                    width: 64, height: 64,
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(32),
                      boxShadow: playing ? [
                        BoxShadow(color: green.withOpacity(0.4), blurRadius: 18, spreadRadius: 2),
                      ] : [],
                    ),
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(32),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(32),
                        onTap: () => playing ? player.pause() : player.play(),
                        child: Center(
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 180),
                            transitionBuilder: (child, anim) => ScaleTransition(
                              scale: Tween<double>(begin: 0.6, end: 1.0).animate(
                                CurvedAnimation(parent: anim, curve: Curves.easeOutBack),
                              ),
                              child: child,
                            ),
                            child: Icon(
                              playing ? Icons.pause : Icons.play_arrow,
                              key: ValueKey(playing),
                              size: 36,
                              color: Colors.black,
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
              IconButton(
                iconSize: 36,
                icon: const Icon(Icons.skip_next),
                onPressed: () => player.seekToNext(),
              ),
              IconButton(
                icon: Icon(
                  store.loop == LoopMode.one ? Icons.repeat_one : Icons.repeat,
                  color: store.loop == LoopMode.off ? Colors.white70 : green,
                ),
                onPressed: store.cycleLoop,
              ),
            ],
          ),
          const SizedBox(height: 20),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              ActionChip(
                avatar: const Icon(Icons.speed, size: 18),
                label: Text('${store.speed}x'),
                onPressed: () => pickSpeed(context),
              ),
              ActionChip(
                avatar: const Icon(Icons.bedtime_outlined, size: 18),
                label: Text(
                  sleep == null
                      ? 'Sleep timer'
                      : '~${sleep.difference(DateTime.now()).inMinutes + 1}m',
                ),
                onPressed: () => pickSleep(context),
              ),
              ActionChip(
                avatar: const Icon(Icons.lyrics_outlined, size: 18),
                label: const Text('Lyrics'),
                onPressed: () => _pageController.animateToPage(
                  1,
                  duration: const Duration(milliseconds: 350),
                  curve: Curves.easeInOutCubic,
                ),
              ),
              _BioChip(s: s),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => StreamBuilder<int?>(
        stream: player.currentIndexStream,
        builder: (c, snap) {
          final i = snap.data;
          if (i == null || i >= store.queue.length) {
            return Scaffold(
              appBar: AppBar(),
              body: const Center(child: Text('Nothing playing')),
            );
          }
          final s = store.queue[i];
          _extractPalette(s);
          final lk = store.liked.contains(s.id);
          final sleep = store.sleepAt;
          final bgColor = _paletteCache[s.id] ?? _col(s.title);
          return AnimatedContainer(
            duration: const Duration(milliseconds: 800),
            curve: Curves.easeInOut,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [bgColor, swt.bg],
                stops: const [0, .7],
              ),
            ),
            child: Scaffold(
              backgroundColor: Colors.transparent,
              appBar: AppBar(
                backgroundColor: Colors.transparent,
                centerTitle: true,
                title: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _pageIndex == 0 ? 'Now playing' : 'Lyrics',
                      style: const TextStyle(fontSize: 14),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: List.generate(2, (j) => AnimatedContainer(
                        duration: const Duration(milliseconds: 250),
                        curve: Curves.easeOut,
                        margin: const EdgeInsets.symmetric(horizontal: 3),
                        width: _pageIndex == j ? 18.0 : 6.0,
                        height: 5,
                        decoration: BoxDecoration(
                          color: _pageIndex == j ? Colors.white : Colors.white30,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      )),
                    ),
                  ],
                ),
                leading: IconButton(
                  icon: const Icon(Icons.keyboard_arrow_down, size: 32),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ),
              body: PageView(
                controller: _pageController,
                onPageChanged: (j) => setState(() => _pageIndex = j),
                children: [
                  _buildPlayerPage(s, lk, sleep),
                  _NowPlayingLyricsPage(key: ValueKey(s.id), s: s),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

// ── Inline full-screen lyrics page (swipe from NowPlaying) ──────────────────
class _NowPlayingLyricsPage extends StatefulWidget {
  final Song s;
  const _NowPlayingLyricsPage({super.key, required this.s});
  @override
  State<_NowPlayingLyricsPage> createState() => _NowPlayingLyricsPageState();
}

class _NowPlayingLyricsPageState extends State<_NowPlayingLyricsPage> {
  List<({int ms, String line})> _lines = [];
  bool _isSynced = false;
  final _keys = <int, GlobalKey>{};
  int _lastIdx = -1;
  bool _scrollScheduled = false;
  bool _fetching = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void didUpdateWidget(_NowPlayingLyricsPage old) {
    super.didUpdateWidget(old);
    if (old.s.id != widget.s.id ||
        old.s.syncedLyrics != widget.s.syncedLyrics ||
        old.s.lyrics != widget.s.lyrics) {
      setState(_reload);
    }
  }

  void _reload() {
    final raw = widget.s.syncedLyrics;
    final parsed = raw != null ? parseLrc(raw) : <({int ms, String line})>[];
    _isSynced = parsed.isNotEmpty;
    _lines = parsed;
    _keys.clear();
    _lastIdx = -1;
    for (var i = 0; i < _lines.length; i++) {
      _keys[i] = GlobalKey();
    }
  }

  void _scrollToLine(int idx) {
    if (idx == _lastIdx) return;
    _lastIdx = idx;
    final key = _keys[idx];
    if (key?.currentContext == null) return;
    Scrollable.ensureVisible(
      key!.currentContext!,
      alignment: 0.5,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  void _scheduleScroll(int idx) {
    if (idx == _lastIdx || _scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (mounted) _scrollToLine(idx);
    });
  }

  Future<void> _fetchLyrics() async {
    setState(() => _fetching = true);
    final s = widget.s;
    final map = await _fetchLrcLibLyrics(s.title, s.artist, durMs: s.dur);
    if (map['plain'] != null) s.lyrics = map['plain'];
    if (map['synced'] != null) s.syncedLyrics = map['synced'];
    if (s.lyrics == null && s.syncedLyrics == null) {
      final plain = await _fetchLyricsOvh(s.title, s.artist);
      if (plain != null) s.lyrics = plain;
    }
    store.save();
    store.ping();
    if (!mounted) return;
    setState(() {
      _fetching = false;
      _reload();
    });
  }

  @override
  Widget build(BuildContext context) {
    final accent = swt.accent;
    final hasAnything = _isSynced || (widget.s.lyrics?.isNotEmpty ?? false);

    if (_fetching) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(color: accent),
            const SizedBox(height: 16),
            Text('Searching for lyrics…', style: TextStyle(color: swt.onSurface2)),
          ],
        ),
      );
    }

    if (!hasAnything) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.lyrics_outlined, size: 56, color: Colors.white12),
            const SizedBox(height: 16),
            Text(
              'No lyrics yet',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: swt.onSurface2),
            ),
            const SizedBox(height: 8),
            Text(
              '${widget.s.title} · ${widget.s.artist}',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: swt.onSurface2),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _fetchLyrics,
              icon: const Icon(Icons.download_outlined, size: 18),
              label: const Text('Find lyrics'),
              style: FilledButton.styleFrom(
                backgroundColor: accent,
                foregroundColor: Colors.black,
              ),
            ),
          ],
        ),
      );
    }

    if (!_isSynced) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(32, 16, 32, 80),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.s.title,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
            const SizedBox(height: 2),
            Text(widget.s.artist,
              style: TextStyle(fontSize: 13, color: swt.onSurface2)),
            const SizedBox(height: 20),
            Text(
              widget.s.lyrics ?? '',
              style: TextStyle(fontSize: 15, height: 1.9, color: swt.onSurface.withOpacity(0.75)),
            ),
          ],
        ),
      );
    }

    return StreamBuilder<Duration>(
      stream: player.positionStream,
      builder: (ctx, snap) {
        final posMs = (snap.data?.inMilliseconds ?? 0) + 100;
        var curIdx = -1;
        for (var i = 0; i < _lines.length; i++) {
          if (_lines[i].ms <= posMs) curIdx = i;
        }
        if (curIdx >= 0) _scheduleScroll(curIdx);
        return ListView.builder(
          padding: const EdgeInsets.fromLTRB(28, 40, 28, 120),
          itemCount: _lines.length,
          itemBuilder: (c, i) {
            final isCur = i == curIdx;
            final isNear = (i - curIdx).abs() <= 1;
            return _LyricLine(
              key: _keys[i],
              text: _lines[i].line,
              isCurrent: isCur,
              isNear: isNear,
              accent: accent,
            );
          },
        );
      },
    );
  }
}

class SeekBar extends StatelessWidget {
  const SeekBar({super.key});
  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration?>(
      stream: player.durationStream,
      builder: (c, ds) {
        final dur = ds.data ?? Duration.zero;
        return StreamBuilder<Duration>(
          stream: player.positionStream,
          builder: (c, ps) {
            final pos = ps.data ?? Duration.zero;
            final mx = dur.inMilliseconds > 0
                ? dur.inMilliseconds.toDouble()
                : 1.0;
            final v = pos.inMilliseconds.toDouble().clamp(0.0, mx).toDouble();
            return Row(
              children: [
                Text(
                  fmtD(pos),
                  style: const TextStyle(fontSize: 11, color: Colors.white70),
                ),
                Expanded(
                  child: Slider(
                    value: v,
                    max: mx,
                    activeColor: green,
                    inactiveColor: Colors.white24,
                    onChanged: dur.inMilliseconds > 0
                        ? (x) => player.seek(Duration(milliseconds: x.round()))
                        : null,
                  ),
                ),
                Text(
                  fmtD(dur),
                  style: const TextStyle(fontSize: 11, color: Colors.white70),
                ),
                const SizedBox(width: 8),
              ],
            );
          },
        );
      },
    );
  }
}

void _showLyricLog(BuildContext c, Song s) {
  showDialog(
    context: c,
    builder: (d) => AlertDialog(
      title: Text('No lyrics for "${s.title}"'),
      content: SizedBox(
        width: double.maxFinite,
        height: 400,
        child: SingleChildScrollView(
          child: SelectableText(
            lyricLog.isEmpty
                ? '(no log yet)'
                : lyricLog.reversed.take(60).join('\n'),
            style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            lyricLog.clear();
            Navigator.pop(d);
          },
          child: const Text('Clear'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(d),
          child: const Text('Close'),
        ),
      ],
    ),
  );
}
class _LyricsChip extends StatefulWidget {
  final Song s;
  const _LyricsChip({required this.s});
  @override
  State<_LyricsChip> createState() => _LyricsChipState();
}

class _LyricsChipState extends State<_LyricsChip> {
  bool _fetching = false;

  Future<void> _fetchAndOpen() async {
    final s = widget.s;
    if (s.lyrics != null || s.syncedLyrics != null) {
      _open(s);
      return;
    }
    setState(() => _fetching = true);
    final map = await _fetchLrcLibLyrics(s.title, s.artist, durMs: s.dur);
    if (map['plain'] != null) s.lyrics = map['plain'];
    if (map['synced'] != null) s.syncedLyrics = map['synced'];
    // Fallback to OVH if LrcLib returned nothing
    if (s.lyrics == null && s.syncedLyrics == null) {
      final plain = await _fetchLyricsOvh(s.title, s.artist);
      if (plain != null) s.lyrics = plain;
    }
    store.save();
    store.ping();
    if (!mounted) return;
    setState(() => _fetching = false);
    if (s.lyrics == null && s.syncedLyrics == null) {
      if (mounted) _showLyricLog(context, s);
      return;
    }
    _open(s);
  }

  void _open(Song s) {
    _showSheet(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: true,
      backgroundColor: swt.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => LyricsSheet(s: s),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ActionChip(
      avatar: _fetching
          ? SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2, color: green),
            )
          : const Icon(Icons.lyrics_outlined, size: 18),
      label: const Text('Lyrics'),
      onPressed: _fetching ? null : _fetchAndOpen,
    );
  }
}

Future<Map<String, dynamic>?> _fetchArtistBio(String artist) async {
  if (artist == 'Unknown artist' || artist.trim().isEmpty) return null;
  try {
    final a = Uri.encodeComponent(artist);
    final uri = Uri.parse(
      'https://ws.audioscrobbler.com/2.0/?method=artist.getInfo&artist=$a&api_key=43693facbb24d1ac893a5d813b137c15&format=json&autocorrect=1',
    );
    final res = await http.get(uri).timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) return null;
    final j = jsonDecode(res.body) as Map<String, dynamic>;
    final art = j['artist'] as Map<String, dynamic>?;
    if (art == null) return null;
    var bio = ((art['bio'] as Map?)?['summary'] as String? ?? '').trim();
    bio = bio.replaceAll(RegExp(r'<a[^>]*>.*?</a>', dotAll: true), '').trim();
    bio = bio.replaceAll(RegExp(r'\s+'), ' ').trim();
    final tags = ((art['tags'] as Map?)?['tag'] as List? ?? [])
        .map((t) => (t as Map)['name'] as String? ?? '')
        .where((t) => t.isNotEmpty)
        .take(5)
        .toList();
    final listeners = art['stats']?['listeners'] as String?;
    final playcount = art['stats']?['playcount'] as String?;
    return {
      'bio': bio.isEmpty ? null : bio,
      'tags': tags,
      'listeners': listeners,
      'playcount': playcount,
    };
  } catch (_) {
    return null;
  }
}

class _BioChip extends StatefulWidget {
  final Song s;
  const _BioChip({required this.s});
  @override
  State<_BioChip> createState() => _BioChipState();
}

class _BioChipState extends State<_BioChip> {
  bool _fetching = false;

  Future<void> _fetchAndOpen() async {
    final s = widget.s;
    if (s.artist == 'Unknown artist') {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Fix artist name first to load bio')),
      );
      return;
    }
    setState(() => _fetching = true);
    final data = await _fetchArtistBio(s.artist);
    if (!mounted) return;
    setState(() => _fetching = false);
    if (data == null || (data['bio'] == null && (data['tags'] as List).isEmpty)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No bio found for ${s.artist}')),
      );
      return;
    }
    _showSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: swt.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => _ArtistBioSheet(artist: s.artist, data: data),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ActionChip(
      avatar: _fetching
          ? SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2, color: green),
            )
          : const Icon(Icons.person_outline, size: 18),
      label: const Text('Artist'),
      onPressed: _fetching ? null : _fetchAndOpen,
    );
  }
}

class _ArtistBioSheet extends StatelessWidget {
  final String artist;
  final Map<String, dynamic> data;
  const _ArtistBioSheet({required this.artist, required this.data});

  String _fmt(String? n) {
    if (n == null) return '';
    final v = int.tryParse(n);
    if (v == null) return n;
    if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(1)}M';
    if (v >= 1000) return '${(v / 1000).toStringAsFixed(0)}K';
    return n;
  }

  @override
  Widget build(BuildContext context) {
    final bio = data['bio'] as String?;
    final tags = (data['tags'] as List).cast<String>();
    final listeners = _fmt(data['listeners'] as String?);
    final playcount = _fmt(data['playcount'] as String?);
    return DraggableScrollableSheet(
      initialChildSize: 0.6,
      minChildSize: 0.4,
      maxChildSize: 0.92,
      expand: false,
      builder: (_, sc) => ListView(
        controller: sc,
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
        children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: Colors.white24,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            artist,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
          ),
          if (listeners.isNotEmpty || playcount.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              [
                if (listeners.isNotEmpty) '$listeners listeners',
                if (playcount.isNotEmpty) '$playcount plays',
              ].join('  ·  '),
              style: const TextStyle(color: Colors.white54, fontSize: 13),
            ),
          ],
          if (tags.isNotEmpty) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: tags
                  .map((t) => Chip(
                        label: Text(t, style: const TextStyle(fontSize: 12)),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                      ))
                  .toList(),
            ),
          ],
          if (bio != null) ...[
            const SizedBox(height: 16),
            Text(bio, style: const TextStyle(fontSize: 14, height: 1.6, color: Colors.white70)),
          ],
        ],
      ),
    );
  }
}

class LyricsSheet extends StatefulWidget {
  final Song s;
  const LyricsSheet({super.key, required this.s});
  @override
  State<LyricsSheet> createState() => _LyricsSheetState();
}

class _LyricsSheetState extends State<LyricsSheet> {
  late List<({int ms, String line})> _lines;
  late bool _isSynced;
  final _keys = <int, GlobalKey>{};
  int _lastIdx = -1;
  bool _scrollScheduled = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    final raw = widget.s.syncedLyrics;
    final parsed = raw != null ? parseLrc(raw) : <({int ms, String line})>[];
    _isSynced = parsed.isNotEmpty;
    _lines = parsed;
    _keys.clear();
    _lastIdx = -1;
    for (var i = 0; i < _lines.length; i++) {
      _keys[i] = GlobalKey();
    }
  }

  void _scrollToLine(int idx) {
    if (idx == _lastIdx) return;
    _lastIdx = idx;
    final key = _keys[idx];
    if (key?.currentContext == null) return;
    Scrollable.ensureVisible(
      key!.currentContext!,
      alignment: 0.5,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  void _scheduleScroll(int idx) {
    if (idx == _lastIdx || _scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (mounted) _scrollToLine(idx);
    });
  }

  @override
  Widget build(BuildContext context) {
    final accent = swt.accent;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      maxChildSize: 0.92,
      minChildSize: 0.3,
      builder: (_, sc) => Column(
        children: [
          const SizedBox(height: 12),
          Container(
            width: 40, height: 4,
            decoration: BoxDecoration(
              color: Colors.white24,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.white54),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          Text(widget.s.title,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          Text(widget.s.artist,
            style: const TextStyle(color: Colors.white54, fontSize: 13)),
          const Divider(height: 24, color: Colors.white12),
          Expanded(
            child: _isSynced
              ? StreamBuilder<Duration>(
                  stream: player.positionStream,
                  builder: (ctx, snap) {
                    final posMs = (snap.data?.inMilliseconds ?? 0) + 100;
                    var curIdx = -1;
                    for (var i = 0; i < _lines.length; i++) {
                      if (_lines[i].ms <= posMs) curIdx = i;
                    }
                    if (curIdx >= 0) _scheduleScroll(curIdx);
                    return ListView.builder(
                      controller: sc,
                      padding: const EdgeInsets.fromLTRB(24, 40, 24, 120),
                      itemCount: _lines.length,
                      itemBuilder: (c, i) {
                        final isCur = i == curIdx;
                        final isNear = (i - curIdx).abs() <= 1;
                        return _LyricLine(
                          key: _keys[i],
                          text: _lines[i].line,
                          isCurrent: isCur,
                          isNear: isNear,
                          accent: accent,
                        );
                      },
                    );
                  },
                )
              : SingleChildScrollView(
                  controller: sc,
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 32),
                  child: Text(
                    widget.s.lyrics ?? '',
                    style: TextStyle(
                      fontSize: 15, height: 1.9,
                      color: swt.onSurface.withOpacity(0.75),
                    ),
                  ),
                ),
          ),
        ],
      ),
    );
  }
}

class _LyricLine extends StatelessWidget {
  final String text;
  final bool isCurrent, isNear;
  final Color accent;
  const _LyricLine({
    super.key,
    required this.text,
    required this.isCurrent,
    required this.isNear,
    required this.accent,
  });

  @override
  Widget build(BuildContext context) {
    // Fixed font size — scale via Transform to avoid layout shift / words-fall-down
    const baseSize = 15.0;
    final scale = isCurrent ? 1.22 : isNear ? 1.05 : 1.0;
    final color = isCurrent
        ? Colors.white
        : isNear
            ? Colors.white.withOpacity(0.50)
            : Colors.white.withOpacity(0.20);
    final weight = isCurrent ? FontWeight.w700 : FontWeight.w500;

    // AnimatedScale grows the line visually beyond its laid-out box (it
    // scales at paint time, not layout time), which bled the enlarged
    // current/near line into the rows above/below it. Reserve real extra
    // vertical space sized for the max scale so growth pushes neighbors
    // apart instead of overlapping them.
    final extraVPad = baseSize * 1.35 * (scale - 1) / 2;
    return AnimatedContainer(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
      padding: EdgeInsets.symmetric(
        vertical: (isCurrent ? 10 : isNear ? 7 : 5) + extraVPad,
      ),
      child: AnimatedScale(
        scale: scale,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        alignment: Alignment.centerLeft,
        child: AnimatedDefaultTextStyle(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
          style: TextStyle(
            fontSize: baseSize,
            fontWeight: weight,
            color: color,
            height: 1.35,
          ),
          child: isCurrent
              ? ShaderMask(
                  blendMode: BlendMode.srcIn,
                  shaderCallback: (bounds) => LinearGradient(
                    colors: [accent, Colors.white],
                    stops: const [0.0, 1.0],
                  ).createShader(bounds),
                  child: Text(text),
                )
              : Text(text),
        ),
      ),
    );
  }
}

// ── Theme tile used in picker ────────────────────────────────────────────────
class _ThemeTile extends StatelessWidget {
  final String emoji, name, desc;
  final bool selected;
  final Color accentColor;
  final VoidCallback onTap;
  const _ThemeTile({
    required this.emoji, required this.name, required this.desc,
    required this.selected, required this.accentColor, required this.onTap,
  });
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: selected ? accentColor.withOpacity(0.15) : swt.surface2,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected ? accentColor : Colors.white12,
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Row(
          children: [
            Text(emoji, style: const TextStyle(fontSize: 24)),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name, style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: selected ? accentColor : swt.onSurface,
                  )),
                  const SizedBox(height: 2),
                  Text(desc, style: TextStyle(
                    fontSize: 12, color: swt.onSurface2,
                  )),
                ],
              ),
            ),
            if (selected)
              Icon(Icons.check_circle, color: accentColor, size: 20),
          ],
        ),
      ),
    );
  }
}
