import 'dart:convert';
import 'dart:io';

import 'package:flatpak_dart/flatpak_dart.dart';
import 'package:flutter/foundation.dart';

/// Display metadata resolved from a remote's AppStream catalog for a
/// single Flatpak app. `flatpak_dart` only exposes the raw ref/ostree
/// metadata (name/summary/icon straight off the flatpak metadata file);
/// everything richer (long description, developer, categories,
/// screenshots) comes from AppStream, which is why this lookup is a
/// separate step layered on top of `FlatpakClient`.
class AppstreamComponentInfo {
  final String name;
  final String summary;
  final String description;
  final String developer;
  final List<String> categories;

  /// `{'type': 'local'|'remote', 'path': <file path or URL>}` entries.
  final List<Map<String, String>> icons;

  /// `{'images': [{'url', 'width'}]}` per screenshot.
  final List<Map<String, dynamic>> screenshots;

  final String contentRatingType;
  final Map<String, String> contentRating;

  const AppstreamComponentInfo({
    this.name = '',
    this.summary = '',
    this.description = '',
    this.developer = '',
    this.categories = const [],
    this.icons = const [],
    this.screenshots = const [],
    this.contentRatingType = '',
    this.contentRating = const {},
  });

  static const empty = AppstreamComponentInfo();

  bool get isEmpty =>
      name.isEmpty && summary.isEmpty && description.isEmpty;
}

/// Looks up apps in the AppStream catalogs flatpak downloads for each remote,
/// through flatpak_dart's [FlatpakAppStream]. That picks the catalog of an
/// architecture this machine runs, caches the parsed catalog under
/// XDG_CACHE_HOME, and parses it again when flatpak downloads a new one.
class AppstreamCatalogService {
  AppstreamCatalogService(this._appStream);

  final FlatpakAppStream _appStream;

  /// Lookups and refreshes run one at a time: a refresh closes the open
  /// catalogs, which would fail a lookup still reading one.
  Future<void> _last = Future.value();

  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _last.then((_) => action());
    _last = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// The catalog file of [remote], or null when none has been downloaded.
  String? _catalogPath(String remote) {
    try {
      return _appStream.catalogPath(remote);
    } catch (e) {
      debugPrint('[AppstreamCatalogService] No catalog for "$remote": $e');
      return null;
    }
  }

  bool hasCatalog(String remote) => _catalogPath(remote) != null;

  /// Which download of [remote]'s catalog is on disk: flatpak moves the
  /// `active` link to a new directory, or rewrites the file.
  String? _catalogStamp(String remote) {
    final path = _catalogPath(remote);
    if (path == null) return null;
    try {
      final file = File(path);
      return '${file.resolveSymbolicLinksSync()} '
          '${file.statSync().modified.millisecondsSinceEpoch}';
    } catch (_) {
      return path;
    }
  }

  /// Downloads [remote]'s catalog with [download] and says whether a
  /// different one is now on disk.
  Future<bool> refresh(
    String remote,
    Future<bool> Function(String remote) download,
  ) =>
      _serialized(() async {
        final before = _catalogStamp(remote);
        if (!await download(remote)) return false;
        return _catalogStamp(remote) != before;
      });

  /// Display metadata for each of [appIds] that [remote]'s catalog lists.
  /// Apps it does not list, and every app when there is no catalog, are
  /// missing from the result. Never throws.
  Future<Map<String, AppstreamComponentInfo>> lookupAll({
    required String remote,
    required Iterable<String> appIds,
  }) =>
      _serialized(() async {
        final path = _catalogPath(remote);
        if (path == null) return const <String, AppstreamComponentInfo>{};
        // flatpak exports the icons beside the catalog file.
        final iconsDir = '${File(path).parent.path}/icons';
        final ids = appIds.toSet();
        try {
          final details = await _appStream.componentDetails(
            [...ids, for (final id in ids) '$id.desktop'],
            remote: remote,
          );
          final result = <String, AppstreamComponentInfo>{};
          for (final id in ids) {
            final detail = details[id] ?? details['$id.desktop'];
            if (detail != null) result[id] = _infoOf(detail, iconsDir);
          }
          return result;
        } catch (e) {
          debugPrint(
            '[AppstreamCatalogService] Lookup in "$remote" failed: $e',
          );
          return const <String, AppstreamComponentInfo>{};
        }
      });

  AppstreamComponentInfo _infoOf(ComponentDetail detail, String iconsDir) {
    final component = detail.component;
    // Grouped by screenshot so the UI picks the widest image of each one
    // instead of showing every source and thumbnail.
    final byScreenshot = <int, List<Map<String, dynamic>>>{};
    for (final image in detail.screenshotImages) {
      byScreenshot
          .putIfAbsent(image.screenshotId, () => [])
          .add({'url': image.url, 'width': image.width ?? 0});
    }
    return AppstreamComponentInfo(
      name: component.name,
      summary: component.summary ?? '',
      description: component.description ?? '',
      developer: component.developerName ?? '',
      categories: detail.categories,
      icons: _iconsFor(detail.icons, component.id, iconsDir),
      screenshots: [
        for (final images in byScreenshot.values) {'images': images},
      ],
      contentRatingType: component.contentRatingType ?? '',
    );
  }

  /// Most components declare only a `stock` icon, whose value is a bare id
  /// rather than a path, but flatpak still exports `<id>.png` beside the
  /// catalog, so prefer that file and fall back to a remote URL.
  List<Map<String, String>> _iconsFor(
    List<ComponentIconRow> rows,
    String componentId,
    String iconsDir,
  ) {
    final names = [
      for (final row in rows)
        if (!row.value.startsWith('http') && row.value.contains('.'))
          row.value,
      '$componentId.png',
    ];
    for (final size in ['128x128', '64x64']) {
      for (final name in names) {
        final file = File('$iconsDir/$size/$name');
        if (file.existsSync()) {
          return [
            {'type': 'local', 'path': file.path},
          ];
        }
      }
    }

    ComponentIconRow? remote;
    for (final row in rows) {
      if (row.value.startsWith('http') &&
          (remote == null || (row.width ?? 0) > (remote.width ?? 0))) {
        remote = row;
      }
    }
    return remote == null
        ? const []
        : [
            {'type': 'remote', 'path': remote.value},
          ];
  }
}

/// Small helper so callers can turn [AppstreamComponentInfo] into the
/// legacy JSON-string shape (`appdata`, `metadata`) that
/// [DiscoveryCubit]'s existing `jsonDecode`-based helpers expect, without
/// having to touch that presentation-layer code.
String encodeAppdataJson(AppstreamComponentInfo info) => jsonEncode({
      'description': info.description,
      'icons': info.icons,
      'screenshots': info.screenshots,
    });

String encodeMetadataJson(AppstreamComponentInfo info) => jsonEncode({
      'developer': info.developer,
      'categories': info.categories,
    });
