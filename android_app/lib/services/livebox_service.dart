import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import '../models/channel.dart';
import '../models/decoder_status.dart';
import '../models/remote_key.dart';
import 'network_permission_service.dart';
import 'storage_service.dart';

class LiveboxService extends ChangeNotifier {
  final StorageService storage;
  final http.Client _client;
  final NetworkPermissionService _permissionService;

  Map<String, String> _keys = {};
  Map<String, String> _epgIds = {};
  List<Channel> _allChannels = [];
  bool _isDataLoaded = false;

  LiveboxService({
    StorageService? storage,
    http.Client? client,
    NetworkPermissionService? permissionService,
  }) : storage = storage ?? StorageService(),
       _client = client ?? http.Client(),
       _permissionService = permissionService ?? NetworkPermissionService();

  String? _lastError;
  DecoderStatus? _lastStatus;

  List<Channel> get allChannels => _allChannels;
  bool get isDataLoaded => _isDataLoaded;
  String? get lastError => _lastError;
  // Dernier statut connu du décodeur, partagé entre tous les écrans qui appellent getStatus().
  DecoderStatus? get lastStatus => _lastStatus;

  String _describeError(Object error) {
    if (error is TimeoutException) {
      return 'Délai d\'attente dépassé : le décodeur ne répond pas.';
    }
    if (error is SocketException) {
      return 'Connexion impossible : ${error.message}';
    }
    if (error is FormatException) {
      return 'Réponse invalide reçue du décodeur.';
    }
    return error.toString();
  }

  Future<void> init() async {
    if (_isDataLoaded) return;
    try {
      final keysStr = await rootBundle.loadString('assets/keys.json');
      final keysMap = jsonDecode(keysStr) as Map<String, dynamic>;
      _keys = keysMap.map((k, v) => MapEntry(k, v.toString()));
    } catch (e) {
      developer.log(
        'Échec du chargement de assets/keys.json',
        name: 'LiveboxService',
        error: e,
      );
    }

    try {
      final epgStr = await rootBundle.loadString('assets/epg_ids.json');
      final epgMap = jsonDecode(epgStr) as Map<String, dynamic>;
      _epgIds = epgMap.map((k, v) => MapEntry(k, v.toString()));

      // Construction de la liste des chaînes
      final favs = await storage.getFavorites();
      final Map<String, Channel> channelsByEpg = {};

      // 1. Ajouter les chaînes nommées
      epgMap.forEach((key, val) {
        final epgId = val.toString();
        final numVal = int.tryParse(key);
        if (numVal == null) {
          // C'est un nom (ex: TF1)
          channelsByEpg.putIfAbsent(
            epgId,
            () => Channel(
              name: key,
              epgId: epgId,
              isFavorite: favs.contains(epgId),
            ),
          );
        }
      });

      // 2. Associer les numéros de chaînes
      epgMap.forEach((key, val) {
        final epgId = val.toString();
        final numVal = int.tryParse(key);
        if (numVal != null && channelsByEpg.containsKey(epgId)) {
          final existing = channelsByEpg[epgId]!;
          channelsByEpg[epgId] = Channel(
            name: existing.name,
            number: numVal,
            epgId: epgId,
            isFavorite: favs.contains(epgId),
          );
        }
      });

      final list = channelsByEpg.values.toList();
      list.sort((a, b) {
        if (a.number != null && b.number != null) {
          return a.number!.compareTo(b.number!);
        } else if (a.number != null) {
          return -1;
        } else if (b.number != null) {
          return 1;
        }
        return a.name.compareTo(b.name);
      });

      _allChannels = list;
      _isDataLoaded = true;
    } catch (e) {
      developer.log(
        'Échec du chargement de assets/epg_ids.json',
        name: 'LiveboxService',
        error: e,
      );
    }
  }

  Future<String> _getBaseUrl() async {
    final ip = await storage.getIp();
    final port = await storage.getPort();
    final cleanIp = ip.trim().replaceAll(RegExp(r'^https?://'), '');
    return 'http://$cleanIp:$port/remoteControl/cmd';
  }

  Future<bool> sendKey(RemoteKey key, {int mode = 0}) async {
    return sendKeyRaw(key.keyCode, mode: mode);
  }

  Future<bool> sendKeyRaw(String keyNameOrCode, {int mode = 0}) async {
    if (!await _permissionService.request()) {
      _lastError = "Autorisation d'accès au réseau local refusée.";
      return false;
    }
    try {
      final baseUrl = await _getBaseUrl();
      final keyCode = _keys[keyNameOrCode] ?? keyNameOrCode;
      final uri = Uri.parse(baseUrl).replace(
        queryParameters: {
          'operation': '1',
          'key': keyCode,
          'mode': mode.toString(),
        },
      );

      final response = await _client
          .get(uri)
          .timeout(const Duration(seconds: 3));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final res = data['result'] as Map<String, dynamic>?;
        final ok =
            res != null &&
            (res['responseCode'] == '0' || res['message'] == 'ok');
        if (!ok) _lastError = 'Le décodeur a refusé la commande.';
        return ok;
      }
      _lastError = 'Code HTTP ${response.statusCode}';
      return false;
    } catch (e) {
      _lastError = _describeError(e);
      return false;
    }
  }

  Future<bool> changeChannel(String epgId) async {
    if (!await _permissionService.request()) {
      _lastError = "Autorisation d'accès au réseau local refusée.";
      return false;
    }
    try {
      final baseUrl = await _getBaseUrl();
      // Un epgId numérique est déjà un identifiant EPG résolu (ex: '4' pour France 2) :
      // ne pas le rechercher dans _epgIds, sinon il entrerait en collision avec le numéro de chaîne (ex: n°4 -> France 4).
      final trimmed = epgId.trim();
      final targetEpg = int.tryParse(trimmed) != null
          ? trimmed
          : (_epgIds[trimmed] ?? trimmed);
      final uri = Uri.parse(baseUrl).replace(
        queryParameters: {'operation': '9', 'epg_id': targetEpg, 'uui': '1'},
      );

      final response = await _client
          .get(uri)
          .timeout(const Duration(seconds: 3));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final res = data['result'] as Map<String, dynamic>?;
        final ok =
            res != null &&
            (res['responseCode'] == '0' || res['message'] == 'ok');
        if (!ok) _lastError = 'Le décodeur a refusé le changement de chaîne.';
        return ok;
      }
      _lastError = 'Code HTTP ${response.statusCode}';
      return false;
    } catch (e) {
      _lastError = _describeError(e);
      return false;
    }
  }

  Future<DecoderStatus> getStatus({bool interactive = true}) async {
    final status = await _fetchStatus(interactive: interactive);
    _lastStatus = status;
    notifyListeners();
    return status;
  }

  Future<DecoderStatus> _fetchStatus({required bool interactive}) async {
    final granted = interactive
        ? await _permissionService.request()
        : await _permissionService.isGranted();
    if (!granted) {
      return DecoderStatus.permissionDenied();
    }
    try {
      final baseUrl = await _getBaseUrl();
      final uri = Uri.parse(
        baseUrl,
      ).replace(queryParameters: {'operation': '10'});

      final response = await _client
          .get(uri)
          .timeout(const Duration(seconds: 3));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        return DecoderStatus.fromJson(data);
      } else {
        return DecoderStatus.offline('Code HTTP ${response.statusCode}');
      }
    } catch (e) {
      return DecoderStatus.offline(_describeError(e));
    }
  }

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }
}
