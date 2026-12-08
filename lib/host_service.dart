import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'audio_choice.dart';
import 'board_link.dart';
import 'voice_udp.dart';
import 'protocol.dart';
import 'sims.dart';

/// Runs on the SIM phone (Android). Listens for call and SMS events from the
/// native side and serves them to paired clients over a local WebSocket.
class HostService extends ChangeNotifier {
  HostService._();

  /// One server per process. It outlives the UI: on Android the Flutter engine
  /// is owned by the Application and kept alive by a foreground service, so
  /// closing the screen does not stop the link to the other phone.
  static final HostService instance = HostService._();

  static const _methods = MethodChannel('trrn/telephony');
  static const _events = EventChannel('trrn/events');
  static const _audio = MethodChannel('trrn/audio');
  static const _ble = MethodChannel('trrn/ble');

  /// The paired iPhone is linked over Bluetooth (it may be in the background,
  /// with its Wi-Fi link suspended by iOS).
  bool bleLinked = false;

  /// Bluetooth LE wake channel: wakes the iPhone when Trrn there is in the
  /// background (BleBeacon.kt / BleLink in AppDelegate.swift).
  Future<void> _startBle() async {
    try {
      final ok = await _ble.invokeMethod<bool>('start', {'pin': pin}) ?? false;
      _log(ok ? 'بلوتوث: شغال' : 'بلوتوث: مقفول أو محتاج إذن');
    } on PlatformException catch (e) {
      _log('بلوتوث: ${e.message}');
    }
  }

  void _bleNotify(String payload) {
    _ble.invokeMethod('notify', {'payload': payload}).catchError((_) {});
  }

  static const _audioFrames = EventChannel('trrn/audio_frames');

  /// The ESP32 bridge (Bluetooth hands-free device of this phone).
  final BoardLink board = BoardLink();
  bool _boardWired = false;

  void _wireBoard() {
    if (_boardWired) return;
    _boardWired = true;
    board.onLog = _log;
    var wasReady = false;
    board.addListener(() {
      // The board came back during a call (it restarted): send the call's
      // audio to it again.
      final ready = board.callLinkReady;
      if (ready && !wasReady && audioMethod == 'board' && audioStreaming) {
        _route(true);
      }
      wasReady = ready;
      notifyListeners();
      for (final ws in _clients.toList()) {
        _sendAudio(ws);
      }
      _syncAudio();
    });
    // The call's audio from the board goes to the other phone.
    board.onAudio = (pcm) {
      if (audioMethod == 'board' && audioStreaming) _onAudioFrame(pcm);
    };
  }

  BoardState get boardState => BoardState(
    found: board.found,
    bluetooth: board.bluetooth,
    wifi: board.wifi,
    firmware: board.firmware,
  );

  /// Moves the current call's audio to the board (true) or the earpiece.
  Future<void> _route(bool toBoard) async {
    try {
      await _methods.invokeMethod('audioRoute', {'bluetooth': toBoard});
    } on PlatformException {
      // No call control; Android picks the route.
    }
  }

  /// How call audio reaches the other phone: root or board (ESP32).
  String audioMethod = 'root';

  /// shizuku: ready, no_permission, not_running, not_installed or too_old.
  String shizukuState = 'not_installed';
  bool rootAvailable = false;
  bool rootGranted = false;
  bool rootTelephonyTx = false;
  bool probingRoot = false;
  bool _audioUplinkReady = false;
  bool get audioUplinkReady => _audioUplinkReady;

  /// How the carried phone's voice is put into the call without root:
  /// auto, direct or intercept (see the Shizuku option on the host screen).
  String uplinkMode = 'auto';
  bool audioStreaming = false;
  StreamSubscription<Object?>? _audioSub;

  String pin = '';

  /// Stays the same for the life of this install, so a paired phone can find
  /// this one again after its Wi-Fi address changes (new network, new lease).
  String hostId = '';
  Timer? _netTimer;
  String deviceName = 'Android';
  List<String> addresses = [];
  List<String> missingPermissions = [];
  bool running = false;
  String? error;
  final List<String> log = [];

  HttpServer? _server;
  BonsoirBroadcast? _broadcast;
  StreamSubscription<Object?>? _nativeEvents;
  Timer? _statusTimer;
  final Set<WebSocket> _clients = {};
  final Map<WebSocket, String> _clientNames = {};
  Future<void>? _starting;

  /// The last call event from Android, so a client that (re)connects mid-call
  /// gets the current call state in its welcome message.
  Map<String, Object?>? _lastCall;

  /// The latest call event per SIM; the clients see the busiest one.
  final Map<int, Map<String, Object?>> _callBySub = {};

  List<Sim> sims = [];
  SimSettings simSettings = SimSettings();

  int get clientCount => _clients.length;
  Iterable<String> get clientNames => _clientNames.values;

  Future<void> start() {
    if (running) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    error = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      pin = prefs.getString('host_pin') ?? _newPin();
      hostId = prefs.getString('host_id') ?? _newHostId();
      await prefs.setString('host_id', hostId);
      pairedDevices = prefs.getStringList('paired_devices') ?? [];
      await prefs.setString('host_pin', pin);
      deviceName =
          await _methods.invokeMethod<String>('deviceName') ?? deviceName;

      await refreshPermissions();
      final savedSims = prefs.getString('sim_settings');
      if (savedSims != null) {
        simSettings = SimSettings.fromJson(jsonDecode(savedSims));
      }
      await _refreshSims();
      // Keep the process (and this server) alive when the UI is closed.
      await _methods.invokeMethod('startService');

      _nativeEvents = _events.receiveBroadcastStream().listen(_onNativeEvent);
      _audio.setMethodCallHandler((call) async {
        if (call.method == 'state' && call.arguments is Map) {
          final uplink = call.arguments['uplink'] == true;
          if (uplink != _audioUplinkReady) {
            _audioUplinkReady = uplink;
            _log(uplink ? 'الصوت: الاتجاهين شغال (Telephony TX)' : 'الصوت: استماع فقط (بدون Telephony TX)');
            notifyListeners();
            for (final ws in _clients.toList()) {
              _sendAudio(ws);
            }
          }
        }
      });
      await refreshAudioStatus();
      // No root: ask Shizuku for permission once (its own dialog), then
      // read the state again.
      if (!rootAvailable && shizukuState == 'no_permission') {
        await requestShizuku();
        await Future<void>.delayed(const Duration(seconds: 2));
        await refreshAudioStatus();
      }
      final savedUplink = prefs.getString('uplink_mode');
      if (savedUplink == 'direct') uplinkMode = 'direct';
      if (savedUplink == 'intercept') uplinkMode = 'intercept';
      final saved = prefs.getString('audio_method');
      // Shizuku (listen only: the other side's voice reaches the carried
      // phone, the carried phone's voice does not go into the call unless
      // the phone exposes an uplink path).
      audioMethod = (saved == 'root' || saved == 'board' || saved == 'shizuku')
          ? saved!
          : (rootAvailable
              ? 'root'
              : (shizukuState == 'ready' ? 'shizuku' : 'board'));
      _audioSub = _audioFrames.receiveBroadcastStream().listen(_onAudioFrame);
      await _startBle();
      _wireBoard();
      await board.start();

      _server = await HttpServer.bind(
        InternetAddress.anyIPv4,
        TrrnProtocol.port,
        shared: true,
      );
      _server!.listen(_onRequest);
      await _startVoiceUdp();

      await _announce();

      addresses = await _localAddresses();
      // Wi-Fi changes (another network, a new address from the router): say
      // so on the new network, and tell the iPhone over Bluetooth.
      _netTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _checkNetwork(),
      );
      _statusTimer = Timer.periodic(
        const Duration(minutes: 1),
        (_) => _sendStatus(),
      );
      running = true;
      _log('السيرفر شغال على المنفذ ${TrrnProtocol.port}');
    } catch (e) {
      error = '$e';
      _log('خطأ: $e');
      await stop();
    }
    notifyListeners();
  }

  Future<void> stop() async {
    _statusTimer?.cancel();
    _netTimer?.cancel();
    _netTimer = null;
    await _nativeEvents?.cancel();
    _nativeEvents = null;
    for (final ws in _clients.toList()) {
      await ws.close();
    }
    _clients.clear();
    _clientNames.clear();
    await _broadcast?.stop();
    _broadcast = null;
    await _server?.close(force: true);
    _server = null;
    running = false;
    _lastCall = null;
    _callBySub.clear();
    _relayed = false;
    _localCall = false;
    await _stopAudio();
    await _audioSub?.cancel();
    _ble.invokeMethod('stop').catchError((_) {});
    _audioSub = null;
    try {
      await _methods.invokeMethod('stopService');
    } on PlatformException {
      // Nothing to stop.
    }
    notifyListeners();
  }

  /// Asks for the Android permissions and battery exemption. Needs the
  /// screen to be showing, so the host screen calls it as well as [start].
  Future<void> requestPermissions() async {
    await _methods.invokeMethod('requestPermissions');
    await _methods.invokeMethod('requestIgnoreBatteryOptimizations');
    await refreshPermissions();
  }

  Future<void> refreshPermissions() async {
    if (running) refreshAudioStatus();
    final missing = await _methods.invokeListMethod<String>(
      'missingPermissions',
    );
    final before = missingPermissions.length;
    missingPermissions = (missing ?? []).map((p) => p.split('.').last).toList();
    notifyListeners();
    // Newly granted permissions: read the SIMs and resend what the clients
    // could not get before (contacts, call log, SMS).
    if (running && missingPermissions.length < before) {
      await _refreshSims();
      await _startBle();
      for (final ws in _clients.toList()) {
        _sendSims(ws);
        await _sendContacts(ws);
        await _sendRecents(ws);
        await _sendThreads(ws);
      }
    }
  }

  /// Phones that paired with this one (their device names), kept until the
  /// user unpairs. While there is one, the pairing code is not shown.
  List<String> pairedDevices = [];

  Future<void> _rememberPaired(String name) async {
    if (pairedDevices.contains(name)) return;
    pairedDevices = [...pairedDevices, name];
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('paired_devices', pairedDevices);
    notifyListeners();
  }

  /// Forgets every paired phone and makes a new pairing code, so an old phone
  /// cannot connect again and the code shows for pairing another one.
  Future<void> unpairAll() async {
    pairedDevices = [];
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('paired_devices');
    _log('اتلغى الربط');
    await resetPin();
  }

  Future<void> resetPin() async {
    pin = _newPin();
    _voiceCipher = null;
    _voiceAddress = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('host_pin', pin);
    if (running) await _startBle();
    for (final ws in _clients.toList()) {
      await ws.close(4001, 'pin changed');
    }
    notifyListeners();
  }

  String _newHostId() {
    final r = Random.secure();
    return [
      for (var i = 0; i < 8; i++) r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  /// Announces this phone on the local network (mDNS / Bonjour), with its
  /// [hostId] so a paired phone recognises it on any network.
  Future<void> _announce() async {
    await _broadcast?.stop();
    _broadcast = BonsoirBroadcast(
      service: BonsoirService(
        name: 'Trrn $deviceName',
        type: TrrnProtocol.serviceType,
        port: TrrnProtocol.port,
        attributes: {'v': '${TrrnProtocol.version}', 'id': hostId},
      ),
    );
    await _broadcast!.initialize();
    await _broadcast!.start();
  }

  bool _checkingNetwork = false;

  Future<void> _checkNetwork() async {
    if (_checkingNetwork || !running) return;
    _checkingNetwork = true;
    try {
      final now = await _localAddresses();
      if (listEquals(now, addresses)) return;
      final moved = now.firstOrNull != addresses.firstOrNull;
      addresses = now;
      notifyListeners();
      // Only the Wi-Fi address (listed first) matters to the other phone.
      if (!moved || now.isEmpty) return;
      _log('الشبكة اتغيرت: ${now.first}');
      try {
        await _announce();
      } catch (e) {
        _log('إعلان على الشبكة: $e');
      }
      _bleAddress();
    } finally {
      _checkingNetwork = false;
    }
  }

  /// Tells the iPhone over Bluetooth where this phone is on Wi-Fi now
  /// (`4|<ip>`), for networks that hide phones from each other.
  void _bleAddress() {
    if (addresses.isEmpty) return;
    _bleNotify('4|${addresses.first}');
  }

  String _newPin() => (Random.secure().nextInt(900000) + 100000).toString();

  Future<void> _onRequest(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response
        ..statusCode = HttpStatus.ok
        ..write('Trrn host')
        ..close();
      return;
    }
    final ws = await WebSocketTransformer.upgrade(request);
    ws.pingInterval = const Duration(seconds: 10);
    var authed = false;
    // A client that does not say hello with the right PIN within 10s is dropped.
    final authTimer = Timer(const Duration(seconds: 10), () {
      if (!authed) ws.close(4000, 'no hello');
    });

    ws.listen(
      (frame) async {
        // Binary frames are the other phone's microphone: with the board
        // they go into the call; other methods cannot carry them.
        if (frame is List<int>) {
          if (authed &&
              audioStreaming &&
              frame.isNotEmpty &&
              frame[0] == TrrnProtocol.audioUplink) {
            final pcm = Uint8List.sublistView(Uint8List.fromList(frame), 1);
            if (audioMethod == 'board') {
              board.sendAudio(pcm);
            } else if ((audioMethod == 'root' || audioMethod == 'shizuku') &&
                _audioUplinkReady) {
              _audio.invokeMethod('uplink', {'data': pcm});
            }
          }
          return;
        }
        final msg = TrrnProtocol.decode(frame);
        if (msg == null) return;
        if (!authed) {
          if (msg['t'] == TrrnProtocol.hello && msg['pin'] == pin) {
            authed = true;
            authTimer.cancel();
            _clients.add(ws);
            _clientNames[ws] = '${msg['device'] ?? 'جهاز'}';
            _rememberPaired(_clientNames[ws]!);
            ws.add(
              TrrnProtocol.encode(TrrnProtocol.welcome, {
                'host': deviceName,
                'id': hostId,
                'battery': await _battery(),
                'call': _localCall ? 'idle' : (_lastCall?['state'] ?? 'idle'),
                'number': _lastCall?['number'] ?? '',
                'subId': _lastCall?['subId'] ?? -1,
              }),
            );
            _log('اتوصل: ${_clientNames[ws]}');
            _sendAudio(ws);
            _syncAudio();
            notifyListeners();
            _sendSims(ws);
            await _sendContacts(ws);
            await _sendRecents(ws);
            await _sendThreads(ws);
          } else {
            ws.add(
              TrrnProtocol.encode(TrrnProtocol.denied, {'reason': 'wrong_pin'}),
            );
            await ws.close(4003, 'wrong pin');
          }
          return;
        }
        await _onCommand(ws, msg);
      },
      onDone: () {
        authTimer.cancel();
        if (_clients.remove(ws)) _log('اتفصل: ${_clientNames[ws]}');
        _syncAudio();
        _clientNames.remove(ws);
        notifyListeners();
      },
      onError: (_) {},
      cancelOnError: true,
    );
  }

  Future<void> _onCommand(WebSocket ws, Map<String, Object?> msg) async {
    final type = msg['t'] as String;
    String method;
    Map<String, Object?> args = {};
    switch (type) {
      case TrrnProtocol.answer:
        method = 'answer';
        _relayed = true;
      case TrrnProtocol.hangUp:
        method = 'hangUp';
      case TrrnProtocol.dial:
        method = 'dial';
        args = {
          'number': msg['number'],
          'subId': _simFor(msg['subId'], simSettings.callSim),
        };
        _dialed = '${msg['number'] ?? ''}';
        _relayed = true;
      case TrrnProtocol.sendSms:
        method = 'sendSms';
        args = {
          'to': msg['to'],
          'body': msg['body'],
          'subId': _simFor(msg['subId'], simSettings.smsSim),
          'ref': '${msg['ref'] ?? ''}',
        };
      case TrrnProtocol.dtmf:
        method = 'dtmf';
        args = {'digit': '${msg['digit'] ?? ''}'};
      case TrrnProtocol.mute:
        method = 'mute';
        args = {'on': msg['on'] == true};
      case TrrnProtocol.hold:
        method = 'hold';
        args = {'on': msg['on'] == true};
      case TrrnProtocol.unpair:
        await unpairAll();
        return;
      case TrrnProtocol.audioSettings:
        final m = '${msg['method'] ?? ''}';
        if (m == 'root' || m == 'board' || m == 'shizuku') await setAudioMethod(m);
        return;
      case TrrnProtocol.simSettings:
        await updateSimSettings(SimSettings.fromJson(msg['settings']));
        return;
      case TrrnProtocol.speaker:
        method = 'setSpeaker';
        args = {'on': msg['on'] == true};
      case TrrnProtocol.contactsGet:
        await _sendContacts(ws);
        return;
      case TrrnProtocol.recentsGet:
        await _sendRecents(ws);
        return;
      case TrrnProtocol.recentsDelete:
        await _deleteRecents(msg['ids']);
        return;
      case TrrnProtocol.threadsGet:
        await _sendThreads(ws);
        return;
      case TrrnProtocol.threadGet:
        await _sendThread(ws, msg);
        return;
      default:
        return;
    }
    _log('أمر من التليفون التاني: $type');
    try {
      final ok = await _methods.invokeMethod<bool>(method, args) ?? false;
      ws.add(TrrnProtocol.encode(TrrnProtocol.result, {'cmd': type, 'ok': ok}));
    } on PlatformException catch (e) {
      ws.add(
        TrrnProtocol.encode(TrrnProtocol.result, {
          'cmd': type,
          'ok': false,
          'error': e.code,
        }),
      );
      _log('فشل $type: ${e.message}');
    }
  }

  void _onNativeEvent(Object? event) {
    if (event is! Map) return;
    final fields = event.map((k, v) => MapEntry('$k', v as Object?));
    final type = fields.remove('t') as String?;
    if (type == null) return;
    if (type == 'recents_changed') {
      for (final ws in _clients.toList()) {
        _sendRecents(ws);
      }
      return;
    }
    if (type == 'ble_command') {
      // The iPhone answered over Bluetooth (it was asleep, so no Wi-Fi link
      // yet): the call is the iPhone's, like an answer over Wi-Fi.
      if (fields['command'] == 'A') _relayed = true;
      return;
    }
    if (type == 'ble') {
      bleLinked = fields['linked'] == true;
      if (bleLinked) _bleAddress();
      notifyListeners();
      return;
    }
    if (type == TrrnProtocol.controls) {
      _sendControls();
      return;
    }
    if (type == 'sms_changed') {
      for (final ws in _clients.toList()) {
        _sendThreads(ws);
      }
      return;
    }
    if (type == TrrnProtocol.smsStatus) {
      _broadcastToClients(TrrnProtocol.encode(type, fields));
      return;
    }
    if (type == 'sims_changed') {
      _refreshSims().then((_) {
        for (final ws in _clients.toList()) {
          _sendSims(ws);
        }
      });
      return;
    }
    final subId = (fields['subId'] as num?)?.toInt() ?? -1;
    if (type == TrrnProtocol.call) {
      if (!simSettings.callsOn(subId)) return;
      _onCallEvent(subId, fields);
      return;
    } else if (type == TrrnProtocol.sms) {
      if (!simSettings.smsOn(subId)) return;
      _log('رسالة من ${fields['from']}');
      _bleNotify('2|${fields['from'] ?? ''}|${fields['body'] ?? ''}');
    }
    _broadcastToClients(TrrnProtocol.encode(type, fields));
  }

  String _dialed = '';

  /// The current call was dialed or answered from the other phone.
  bool _relayed = false;

  /// The current call was dialed or answered on this phone itself.
  bool _localCall = false;

  /// Combines the per-SIM call states into the one the clients see: an
  /// active call wins over a ringing one, which wins over idle.
  void _onCallEvent(int subId, Map<String, Object?> fields) {
    _callBySub[subId] = fields;
    Map<String, Object?>? pick(String state) =>
        _callBySub.values.where((f) => f['state'] == state).firstOrNull;
    final busiest = pick('active') ?? pick('ringing');
    final next = busiest == null ? null : Map.of(busiest);
    if (next != null && '${next['number'] ?? ''}'.isEmpty) {
      // Keep the number from ringing, or the one the iPhone dialed.
      final known = '${_lastCall?['number'] ?? ''}';
      next['number'] = known.isNotEmpty ? known : _dialed;
    }
    if (next == null) _dialed = '';
    final before = _lastCall;
    _lastCall = next;
    final changed =
        before?['state'] != next?['state'] ||
        before?['number'] != next?['number'] ||
        before?['subId'] != next?['subId'];
    if (!changed) return;

    // Calls dialed or answered on this phone itself are left alone: the
    // other phone is not told about them and nothing is captured or muted.
    if (next == null) {
      final wasLocal = _localCall;
      _localCall = false;
      _relayed = false;
      if (wasLocal) {
        _syncAudio();
        return;
      }
    } else if (next['state'] == 'active' && !_relayed && !_localCall) {
      _localCall = true;
      if (before?['state'] == 'ringing') {
        // Answered here while it rang on the other phone too: stop the ringing there.
        _broadcastToClients(
          TrrnProtocol.encode(TrrnProtocol.call, {
            'state': 'idle',
            'number': next['number'],
            'subId': next['subId'],
          }),
        );
      }
      _log('مكالمة على التليفون ده: ${next['number']}');
      // With the board connected, Android would send this call to it too.
      if (board.callLinkReady) _route(false);
      return;
    }
    if (_localCall) return;
    final out = next ?? {'state': 'idle', 'number': '', 'subId': subId};
    if (out['state'] == 'ringing') _bleNotify('1|${out['number'] ?? ''}');
    if (out['state'] == 'idle') _bleNotify('3|');
    _log('مكالمة: ${out['state']} ${out['number']}');
    _broadcastCall(out);
    _syncAudio();
  }

  /// The Telecom phase of the current call (see TrrnInCallService.phase).
  String _phase = '';

  /// Sends the call state with Telecom's phase, so the other phone shows
  /// "calling..." until the other side answers.
  Future<void> _broadcastCall(Map<String, Object?> out) async {
    if (out['state'] == 'active') {
      // Telecom binds the in-call service a moment after off-hook: wait up
      // to 1.5 s for it so the phase is known.
      for (var i = 0; i < 7; i++) {
        try {
          final c = await _methods.invokeMapMethod<String, Object?>(
            'callControls',
          );
          _phase = '${c?['phase'] ?? ''}';
        } on PlatformException {
          _phase = '';
        }
        if (_phase.isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      // _sendControls may have sent a newer phase (answered) while this
      // waited: read it once more so a stale "dialing" is not sent after it.
      try {
        final c = await _methods.invokeMapMethod<String, Object?>(
          'callControls',
        );
        final now = '${c?['phase'] ?? ''}';
        if (now.isNotEmpty) _phase = now;
      } on PlatformException {
        // Keep what the loop found.
      }
      if (_lastCall?['state'] != 'active') return;
    } else {
      _phase = '';
    }
    _broadcastToClients(
      TrrnProtocol.encode(TrrnProtocol.call, {...out, 'phase': _phase}),
    );
  }

  /// The SIM to use: the one the client picked, else the default setting
  /// (a positive subscription id), else -1 for Android's default.
  int _simFor(Object? requested, int setting) {
    final picked = (requested as num?)?.toInt();
    if (picked != null && picked > 0) return picked;
    return setting > 0 ? setting : -1;
  }

  Future<void> _refreshSims() async {
    try {
      final list = await _methods.invokeListMethod<Object?>('sims') ?? [];
      sims = [for (final s in list) Sim.fromJson(s)];
    } on PlatformException catch (e) {
      _log('الخطوط: ${e.message}');
    }
    notifyListeners();
  }

  void _sendSims(WebSocket ws) {
    ws.add(
      TrrnProtocol.encode(TrrnProtocol.sims, {
        'list': [for (final s in sims) s.toJson()],
        'settings': simSettings.toJson(),
      }),
    );
  }

  /// Saves new SIM settings (from this screen or a client) and tells every
  /// client, with the call log filtered again.
  Future<void> updateSimSettings(SimSettings settings) async {
    simSettings = settings;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('sim_settings', jsonEncode(settings.toJson()));
    notifyListeners();
    for (final ws in _clients.toList()) {
      _sendSims(ws);
      await _sendRecents(ws);
      await _sendThreads(ws);
    }
  }

  /// Sends this phone's contacts to one client. Skipped quietly without the
  /// contacts permission.
  Future<void> _sendContacts(WebSocket ws) async {
    try {
      final list = await _methods.invokeListMethod<Object?>('contacts') ?? [];
      ws.add(TrrnProtocol.encode(TrrnProtocol.contacts, {'list': list}));
    } on PlatformException catch (e) {
      _log('الأسماء: ${e.message}');
    }
  }

  /// Sends the conversation list to one client, without SIMs whose SMS are
  /// not relayed.
  Future<void> _sendThreads(WebSocket ws) async {
    try {
      final list = await _methods.invokeListMethod<Object?>('threads') ?? [];
      final shown = [
        for (final t in list)
          if (t is! Map ||
              simSettings.smsOn((t['subId'] as num?)?.toInt() ?? -1))
            t,
      ];
      ws.add(TrrnProtocol.encode(TrrnProtocol.threads, {'list': shown}));
    } on PlatformException catch (e) {
      _log('الرسايل: ${e.message}');
    }
  }

  Future<void> _sendThread(WebSocket ws, Map<String, Object?> msg) async {
    try {
      final list =
          await _methods.invokeListMethod<Object?>('thread', {
            'threadId': msg['threadId'] ?? -1,
            'address': msg['address'] ?? '',
            'before': msg['before'],
          }) ??
          [];
      final shown = [
        for (final m in list)
          if (m is! Map ||
              simSettings.smsOn((m['subId'] as num?)?.toInt() ?? -1))
            m,
      ];
      ws.add(
        TrrnProtocol.encode(TrrnProtocol.thread, {
          'threadId': msg['threadId'] ?? -1,
          'address': msg['address'] ?? '',
          'before': msg['before'],
          'list': shown,
        }),
      );
    } on PlatformException catch (e) {
      _log('الرسايل: ${e.message}');
    }
  }

  /// Deletes calls from this phone's call log. The log observer then sends
  /// the new log to every client, so the calls go from all of them.
  Future<void> _deleteRecents(Object? ids) async {
    final list = [
      for (final id in (ids is List ? ids : const []))
        if (id is num) id.toInt(),
    ];
    if (list.isEmpty) return;
    try {
      await _methods.invokeMethod('deleteRecents', {'ids': list});
      _log('اتمسح ${list.length} من سجل المكالمات');
    } on PlatformException catch (e) {
      _log('مسح من سجل المكالمات: ${e.message}');
    }
  }

  /// Sends the call log to one client. Skipped quietly without permission.
  Future<void> _sendRecents(WebSocket ws) async {
    try {
      final list = await _methods.invokeListMethod<Object?>('recents') ?? [];
      final shown = [
        for (final c in list)
          if (c is! Map ||
              simSettings.callsOn((c['subId'] as num?)?.toInt() ?? -1))
            c,
      ];
      ws.add(TrrnProtocol.encode(TrrnProtocol.recents, {'list': shown}));
    } on PlatformException catch (e) {
      _log('سجل المكالمات: ${e.message}');
    }
  }

  Future<void> _sendStatus() async {
    if (_clients.isEmpty) return;
    _broadcastToClients(
      TrrnProtocol.encode(TrrnProtocol.status, {'battery': await _battery()}),
    );
  }

  // MARK: call audio

  /// Reads whether Shizuku and root are usable here.
  Future<void> refreshAudioStatus() async {
    try {
      final status = await _audio.invokeMapMethod<String, Object?>('status');
      shizukuState = '${status?['shizuku'] ?? 'not_installed'}';
      rootAvailable = status?['root'] == true;
      rootGranted = status?['rootGranted'] == true;
      rootTelephonyTx = status?['rootTelephonyTx'] == true;
      _audioUplinkReady = status?['uplink'] == true;
    } on PlatformException {
      // Keep the last known state.
    }
    notifyListeners();
    for (final ws in _clients.toList()) {
      _sendAudio(ws);
    }
  }

  /// Requests Superuser access once, enables call companion permissions, and
  /// checks whether Telephony TX uplink injection is exposed on this phone.
  Future<void> testRoot() async {
    if (probingRoot) return;
    probingRoot = true;
    notifyListeners();
    try {
      final res = await _audio.invokeMapMethod<String, Object?>('probeRoot');
      final ok = res?['ok'] == true;
      final tx = res?['telephonyTx'] == true;
      rootGranted = ok;
      rootTelephonyTx = tx;
      if (!ok) {
        _log('فشل إذن الروت: ${res?['error'] ?? 'مرفوض'}');
      } else if (tx) {
        _log('الروت جاهز: الصوت في الاتجاهين (Telephony TX متاح)');
      } else {
        _log('الروت شغال (Telephony TX مش ظاهر بره المكالمة — جرب أثناء مكالمة)');
      }
      if (ok) {
        _companionAsked = false;
        await _enableCompanion();
      }
    } on PlatformException catch (e) {
      _log('فشل اختبار الروت: ${e.message}');
    } finally {
      probingRoot = false;
      await refreshAudioStatus();
    }
  }

  /// Asks Shizuku for permission (its own dialog).
  Future<void> requestShizuku() async {
    await _audio.invokeMethod('requestShizuku');
  }

  Future<void> setUplinkMode(String mode) async {
    if (mode != 'auto' && mode != 'direct' && mode != 'intercept') return;
    uplinkMode = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('uplink_mode', mode);
    notifyListeners();
  }

  Future<void> setAudioMethod(String method) async {
    if (method != 'root' && method != 'board' && method != 'shizuku') return;
    audioMethod = method;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('audio_method', method);
    if (method == 'root' && rootAvailable && !rootGranted) {
      await testRoot();
    }
    await _stopAudio();
    await refreshAudioStatus();
    _syncAudio();
  }

  bool _companionAsked = false;

  /// Registers Trrn as a call companion through root or Shizuku, once, so
  /// the other phone gets keypad tones, mute, hold and BT routing.
  Future<void> _enableCompanion() async {
    if (_companionAsked) return;
    final String companionMethod;
    if (audioMethod == 'root') {
      if (!rootAvailable) return;
      companionMethod = 'root';
    } else if (audioMethod == 'shizuku') {
      if (shizukuState != 'ready') return;
      companionMethod = 'shizuku';
    } else if (audioMethod == 'board') {
      if (rootAvailable) {
        companionMethod = 'root';
      } else if (shizukuState == 'ready') {
        companionMethod = 'shizuku';
      } else {
        return;
      }
    } else {
      return;
    }
    _companionAsked = true;
    try {
      final ok =
          await _audio.invokeMethod<bool>('enableCompanion', {
            'method': companionMethod,
          }) ??
          false;
      _log(ok ? 'التحكم في المكالمة: جاهز' : 'التحكم في المكالمة: ما اشتغلش');
      if (!ok) _companionAsked = false;
    } on PlatformException catch (e) {
      _companionAsked = false;
      _log('التحكم في المكالمة: ${e.message}');
    }
  }

  /// Sends the in-call controls state (mute, hold, keypad) to clients.
  Future<void> _sendControls() async {
    try {
      final c = await _methods.invokeMapMethod<String, Object?>('callControls');
      // The other side answered (dialing -> active): tell the other phone.
      final phase = '${c?['phase'] ?? ''}';
      final call = _lastCall;
      if (phase != _phase &&
          call != null &&
          call['state'] == 'active' &&
          !_localCall &&
          phase.isNotEmpty &&
          phase != 'ending') {
        _phase = phase;
        _broadcastToClients(
          TrrnProtocol.encode(TrrnProtocol.call, {...call, 'phase': phase}),
        );
      }
      _broadcastToClients(
        TrrnProtocol.encode(TrrnProtocol.controls, {
          'available': c?['bound'] == true,
          'muted': c?['muted'] == true,
          'held': c?['held'] == true,
          'canHold': c?['canHold'] == true,
          // dialing / ringing / active / holding / ending ('' unknown).
          'phase': '${c?['phase'] ?? ''}',
        }),
      );
    } on PlatformException {
      // No controls.
    }
  }

  /// Streams call audio while a call is active and a client is connected.
  Future<void> _syncAudio() async {
    await _enableCompanion();
    if (_lastCall != null) _sendControls();
    final want =
        _lastCall?['state'] == 'active' &&
        _relayed &&
        _clients.isNotEmpty &&
        (audioMethod == 'root' ||
            audioMethod == 'shizuku' ||
            (audioMethod == 'board' && board.callLinkRecent));
    if (want && !audioStreaming && audioMethod == 'board') {
      // The board carries the call both ways: send the call to it over
      // Bluetooth, so this phone stays silent.
      await _route(true);
      audioStreaming = true;
      _log('الصوت: شغال (البوردة)');
      // This phone's screen goes dark ("the call is on your other phone").
      _callScreen(true);
      _callNetLock(true);
      notifyListeners();
      for (final ws in _clients.toList()) {
        _sendAudio(ws);
      }
    } else if (want && !audioStreaming) {
      try {
        final ok =
            await _audio.invokeMethod<bool>('start', {
              'method': audioMethod,
              // Silence this phone and show the dark call screen.
              'quiet': true,
              'number': '${_lastCall?['number'] ?? ''}',
              'uplinkMode': uplinkMode,
            }) ??
            false;
        audioStreaming = ok;
        _log(
          ok ? 'الصوت: شغال ($audioMethod)' : 'الصوت: ما اشتغلش ($audioMethod)',
        );
      } on PlatformException catch (e) {
        _log('الصوت: ${e.message}');
      }
      notifyListeners();
      for (final ws in _clients.toList()) {
        _sendAudio(ws);
      }
    } else if (!want && audioStreaming) {
      await _stopAudio();
    }
  }

  Future<void> _stopAudio() async {
    if (!audioStreaming) return;
    audioStreaming = false;
    _audioUplinkReady = false;
    if (audioMethod == 'board') {
      _callScreen(false);
      _callNetLock(false);
      notifyListeners();
      for (final ws in _clients.toList()) {
        _sendAudio(ws);
      }
      return;
    }
    try {
      await _audio.invokeMethod('stop');
    } on PlatformException {
      // Already stopped.
    }
    notifyListeners();
    for (final ws in _clients.toList()) {
      _sendAudio(ws);
    }
  }

  Future<void> _callNetLock(bool on) async {
    try {
      await _methods.invokeMethod('callNetLock', {'on': on});
    } on PlatformException {
      // Best effort.
    }
  }

  Future<void> _callScreen(bool show) async {
    try {
      await _audio.invokeMethod('callScreen', {
        'show': show,
        'number': '${_lastCall?['number'] ?? ''}',
      });
    } on PlatformException {
      // No dark screen; the call still works.
    }
  }

  // ---- call audio with the other phone over UDP (see voice_udp.dart) ----

  RawDatagramSocket? _voiceSock;
  VoiceCipher? _voiceCipher;
  InternetAddress? _voiceAddress;
  int _voicePort = 0;
  DateTime? _voiceHeard;
  int _downSeq = 0;
  final _udpUp = VoiceCounters('udp mic from phone');
  final _udpDown = VoiceCounters('udp voice to phone');
  int _wsDown = 0;
  Timer? _voiceStatsTimer;

  VoiceCipher get _cipher => _voiceCipher ??= VoiceCipher(pin);

  /// The other phone said hello over UDP in the last 3 s.
  bool get _voiceUdpUp =>
      _voiceAddress != null &&
      _voiceHeard != null &&
      DateTime.now().difference(_voiceHeard!).inSeconds < 3;

  Future<void> _startVoiceUdp() async {
    try {
      final sock = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        TrrnProtocol.voicePort,
      );
      markVoice(sock);
      _voiceSock = sock;
      sock.listen((e) {
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = sock.receive()) != null) {
          _onVoicePacket(d!);
        }
      });
    } on SocketException catch (e) {
      _log('صوت UDP: $e');
    }
  }

  void _onVoicePacket(Datagram d) {
    final opened = _cipher.open(d.data);
    if (opened == null) return;
    final (direction, seq, payload) = opened;
    if (direction == 3) {
      // Hello: this is where the other phone listens. Answer, so it knows
      // UDP gets through.
      _voiceAddress = d.address;
      _voicePort = d.port;
      _voiceHeard = DateTime.now();
      _voiceSock?.send(_cipher.seal(4, seq, Uint8List(0)), d.address, d.port);
    } else if (direction == 2) {
      _voiceHeard = DateTime.now();
      if (audioStreaming && _udpUp.arrived(seq)) {
        if (audioMethod == 'board') {
          board.sendAudio(payload);
        } else if ((audioMethod == 'root' || audioMethod == 'shizuku') &&
            _audioUplinkReady) {
          _audio.invokeMethod('uplink', {'data': payload});
        }
      }
    }
  }

  void _logVoiceStats() {
    if (!audioStreaming) {
      _voiceStatsTimer?.cancel();
      _voiceStatsTimer = null;
      _udpUp.reset();
      return;
    }
    debugPrint(
      '[TrrnVoiceUdp] 5s: ${_udpUp.take()}; ${_udpDown.take()}; '
      'websocket voice to phone $_wsDown; udp ${_voiceUdpUp ? 'up' : 'down'}',
    );
    _wsDown = 0;
  }

  void _onAudioFrame(Object? frame) {
    if (frame is! Uint8List || _clients.isEmpty) return;
    _voiceStatsTimer ??= Timer.periodic(
      const Duration(seconds: 5),
      (_) => _logVoiceStats(),
    );
    if (_voiceUdpUp && _voiceSock != null) {
      _voiceSock!.send(
        _cipher.seal(1, _downSeq++, frame),
        _voiceAddress!,
        _voicePort,
      );
      _udpDown.sent++;
      return;
    }
    _wsDown++;
    final out = Uint8List(frame.length + 1)
      ..[0] = TrrnProtocol.audioDownlink
      ..setRange(1, frame.length + 1, frame);
    for (final ws in _clients) {
      ws.add(out);
    }
  }

  void _sendAudio(WebSocket ws) {
    ws.add(
      TrrnProtocol.encode(TrrnProtocol.audio, {
        'method': audioMethod,
        'shizuku': shizukuState,
        'root': rootAvailable,
        'rootGranted': rootGranted,
        'rootTelephonyTx': rootTelephonyTx,
        'streaming': audioStreaming,
        // Root (when Telephony TX opened) and the ESP32 board carry uplink into the call.
        'uplink':
            audioStreaming &&
            (audioMethod == 'board' ||
                ((audioMethod == 'root' || audioMethod == 'shizuku') &&
                    _audioUplinkReady)),
        // Call audio can also go over UDP on this port (voice_udp.dart).
        'udp': TrrnProtocol.voicePort,
        'board': {
          'found': board.found,
          'bluetooth': board.bluetooth,
          'wifi': board.wifi,
          'firmware': board.firmware,
        },
      }),
    );
  }

  void _broadcastToClients(String frame) {
    for (final ws in _clients) {
      ws.add(frame);
    }
  }

  Future<int> _battery() async {
    try {
      return await _methods.invokeMethod<int>('battery') ?? -1;
    } on PlatformException {
      return -1;
    }
  }

  /// This phone's IPv4 addresses, Wi-Fi first (mobile data addresses are
  /// no use to a phone on the same Wi-Fi).
  Future<List<String>> _localAddresses() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    bool wifi(NetworkInterface i) =>
        i.name.startsWith('wlan') || i.name.startsWith('swlan');
    return [
      for (final i in [...interfaces.where(wifi), ...interfaces.where((i) => !wifi(i))])
        for (final a in i.addresses)
          if (!a.isLoopback) a.address,
    ];
  }

  void _log(String line) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    log.insert(0, '$hh:$mm  $line');
    if (log.length > 100) log.removeLast();
    notifyListeners();
  }
}
