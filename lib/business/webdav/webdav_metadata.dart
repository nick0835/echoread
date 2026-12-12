import 'dart:convert';

import 'package:audio_book/business/audiobook_api/beans/provider_searched_meta_data.dart';
import 'package:audio_book/business/utils/log_utils.dart';
import 'package:audio_book/business/utils/sp_utils.dart';
import 'package:audio_book/business/webdav/webdav_api.dart';
import 'package:audio_book/business/ximalaya_api/XimalayaApi.dart';

/// 一本书的刮削结果。
class WebDavMeta {
  final String title;
  final String author;
  final String description;
  final String coverUrl;
  final List<String> genres;

  const WebDavMeta({
    required this.title,
    required this.author,
    required this.description,
    required this.coverUrl,
    this.genres = const [],
  });

  Map<String, dynamic> toJson() => {
        'title': title,
        'author': author,
        'description': description,
        'coverUrl': coverUrl,
        'genres': genres,
      };

  static WebDavMeta? fromJson(Object? json) {
    if (json is! Map) return null;
    return WebDavMeta(
      title: (json['title'] ?? '') as String,
      // 早期版本把这个字段存成 artist。
      author: (json['author'] ?? json['artist'] ?? '') as String,
      description: (json['description'] ?? '') as String,
      coverUrl: (json['coverUrl'] ?? '') as String,
      genres: json['genres'] is List
          ? (json['genres'] as List).whereType<String>().toList(growable: false)
          : const [],
    );
  }
}

/// 本地刮削：用书名去喜马拉雅搜封面、作者、简介和分类，结果只存本机。
class WebDavMetadata {
  WebDavMetadata._();

  static String _key(String bookPath) => 'webdav_meta_${WebDavApi.djb2Hex(bookPath)}';

  static WebDavMeta? load(String bookPath) {
    final json = SPUtils.prefs?.getString(_key(bookPath));
    if (json == null || json.isEmpty) return null;
    try {
      return WebDavMeta.fromJson(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }

  static void save(String bookPath, WebDavMeta meta) {
    SPUtils.prefs?.setString(_key(bookPath), jsonEncode(meta.toJson()));
  }

  static void clear(String bookPath) {
    SPUtils.prefs?.remove(_key(bookPath));
  }

  /// 按书名搜喜马拉雅，返回候选，由用户在详情页挑一个最像的。
  static Future<List<ProviderSearchedMetaData>> search(String bookName) async {
    final keyword = bookName.trim();
    if (keyword.isEmpty) return const [];
    try {
      return await XimalayaApi().searchBooks(keyword: keyword);
    } catch (e) {
      LogUtils.loge('WEBDAV', 'metadata search failed: $e');
      return const [];
    }
  }

  /// 喜马拉雅搜索结果里 `publisher` 固定是域名 `ximalaya.com`，真正的作者/主播在
  /// `subtitle`（来自 AlbumWrap.subTitle）。
  static WebDavMeta? fromCandidate(ProviderSearchedMetaData candidate) {
    final title = (candidate.title ?? '').trim();
    if (title.isEmpty) return null;
    return WebDavMeta(
      title: title,
      author: (candidate.subtitle ?? '').trim(),
      description: (candidate.description ?? '').trim(),
      coverUrl: (candidate.cover ?? '').trim(),
      genres: (candidate.genres ?? const <String>[])
          .map((genre) => genre.trim())
          .where((genre) => genre.isNotEmpty)
          .toList(growable: false),
    );
  }
}
