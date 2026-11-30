import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

const _latestReleaseUrl =
    'https://github.com/SergejKolesnik/salon-board/releases/latest/download/latest.json';

/// Checks GitHub Releases for a newer, checksum-verified Android package.
class MobileUpdateService {
  MobileUpdateService({Dio? dio}) : _dio = dio ?? Dio();

  final Dio _dio;

  Future<MobileUpdate?> checkForUpdate() async {
    final response = await _dio.get<Object?>(
      _latestReleaseUrl,
      options: Options(
        responseType: ResponseType.json,
        sendTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 15),
        headers: {'Cache-Control': 'no-cache'},
      ),
    );
    final metadata = _parseMetadata(response.data);
    final current = int.tryParse((await PackageInfo.fromPlatform()).buildNumber) ?? 0;
    if (metadata.buildNumber <= current) return null;
    return metadata;
  }

  Future<String> download(MobileUpdate update) async {
    final directory = await getTemporaryDirectory();
    final partial = File('${directory.path}/body-balance-update.apk.part');
    final apk = File('${directory.path}/body-balance-update.apk');
    await partial.delete().catchError((_) => partial);
    await _dio.download(
      update.downloadUrl,
      partial.path,
      options: Options(
        followRedirects: true,
        sendTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(minutes: 3),
      ),
    );
    final actualHash = (await sha256.bind(partial.openRead()).first).toString();
    if (actualHash.toLowerCase() != update.sha256.toLowerCase()) {
      await partial.delete();
      throw const FormatException('Контрольна сума APK не збігається.');
    }
    if (await apk.exists()) await apk.delete();
    await partial.rename(apk.path);
    return apk.path;
  }

  MobileUpdate _parseMetadata(Object? raw) {
    final value = raw is String ? jsonDecode(raw) : raw;
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Некоректні дані оновлення.');
    }
    final buildNumber = int.tryParse(value['build_number']?.toString() ?? '');
    final name = value['version_name']?.toString();
    final downloadUrl = value['apk_url']?.toString();
    final hash = value['sha256']?.toString();
    final uri = Uri.tryParse(downloadUrl ?? '');
    if (buildNumber == null || name == null || name.isEmpty || uri == null ||
        uri.scheme != 'https' || uri.host != 'github.com' ||
        hash == null || !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(hash)) {
      throw const FormatException('Некоректні дані оновлення.');
    }
    return MobileUpdate(
      buildNumber: buildNumber,
      versionName: name,
      downloadUrl: uri.toString(),
      sha256: hash,
    );
  }
}

class MobileUpdate {
  const MobileUpdate({
    required this.buildNumber,
    required this.versionName,
    required this.downloadUrl,
    required this.sha256,
  });

  final int buildNumber;
  final String versionName;
  final String downloadUrl;
  final String sha256;
}
