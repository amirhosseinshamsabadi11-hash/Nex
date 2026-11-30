import 'dart:convert';
import 'dart:io' show gzip, File, Directory;
import 'dart:typed_data';
import 'package:image_picker/image_picker.dart';
import 'package:video_player/video_player.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:share_plus/share_plus.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

void main() => runApp(const NexusApp());

class NexusApp extends StatelessWidget {
  const NexusApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Nexus Messenger',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xff2aabee),
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xff0e1621),
        useMaterial3: true,
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xff17212b),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: BorderSide.none,
          ),
        ),
      ),
      home: const ChatPage(),
    );
  }
}

class ChatPage extends StatefulWidget {
  const ChatPage({super.key});

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  RTCPeerConnection? _pc;
  RTCDataChannel? _channel;

  final TextEditingController _message = TextEditingController();
  final TextEditingController _link = TextEditingController();
  final ScrollController _scroll = ScrollController();

  final List<_ChatMessage> _messages = [];
  final Map<String, _IncomingMedia> _incomingMedia = {};
  final ImagePicker _picker = ImagePicker();
  static const int _maxMediaBytes = 6 * 1024 * 1024;
  static const int _chunkChars = 12000;

  String _status = 'Not connected';
  String? _lastInvite;
  bool _busy = false;

  static const Map<String, dynamic> _config = {
    'iceServers': [
      {'urls': 'stun:stun.l.google.com:19302'},
    ],
  };

  Future<void> _newPeer() async {
    await _disposePeer();

    _setStatus('Creating peer connection...');
    _pc = await createPeerConnection(_config);

    _pc!.onConnectionState = (state) {
      if (mounted) {
        setState(() => _status = 'Connection: ${state.name}');
      }
    };

    _pc!.onDataChannel = (channel) {
      _attachChannel(channel);
    };
  }

  void _attachChannel(RTCDataChannel channel) {
    _channel = channel;

    channel.onDataChannelState = (state) {
      if (mounted) {
        setState(() => _status = 'Data channel: ${state.name}');
      }
    };

    channel.onMessage = (data) {
      if (!mounted) return;
      final text = data.text;
      if (text.startsWith('NEXUS_MEDIA:')) {
        _handleMediaPacket(text.substring('NEXUS_MEDIA:'.length));
        return;
      }
      setState(() => _messages.add(_ChatMessage(text, false)));
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: const Text('New message received'),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ));
      _scrollToBottom();
    };
  }

  Future<void> _createInvite() async {
    if (_busy) return;

    setState(() {
      _busy = true;
      _status = 'Step 1: Starting...';
    });

    try {
      _setStatus('Step 1: Creating peer connection');
      await _newPeer();

      _setStatus('Step 2: Creating data channel');
      final channel = await _pc!.createDataChannel(
        'nexus-chat',
        RTCDataChannelInit()..ordered = true,
      );
      _attachChannel(channel);

      _setStatus('Step 3: Creating offer');
      final offer = await _pc!.createOffer();

      _setStatus('Step 4: Setting local description');
      await _pc!.setLocalDescription(offer);

      _setStatus('Step 5: Waiting for ICE candidates');
      await _waitForIce();

      _setStatus('Step 6: Reading local description');
      final local = await _pc!.getLocalDescription();

      if (local == null || local.sdp == null || local.sdp!.isEmpty) {
        throw Exception('Could not create local offer.');
      }

      _lastInvite = _pack({
        'kind': 'offer',
        'sdp': local.sdp,
        'type': local.type,
      });

      _link.text = _lastInvite!;

      _setStatus('Invite ready — copy or share it with your contact');
    } catch (e, stackTrace) {
      debugPrint('Create invite failed: $e');
      debugPrint('$stackTrace');
      _showError('Could not create invite:\n$e');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _acceptInvite() async {
    final raw = _link.text.trim();

    if (raw.isEmpty) {
      _showError('Paste an invite link first.');
      return;
    }

    setState(() {
      _busy = true;
      _status = 'Accepting invite...';
    });

    try {
      final payload = _unpack(raw);

      if (payload['kind'] != 'offer') {
        throw Exception('This is not an invite link.');
      }

      _setStatus('Creating peer connection');
      await _newPeer();

      _setStatus('Applying remote invite');
      await _pc!.setRemoteDescription(
        RTCSessionDescription(
          payload['sdp'] as String,
          payload['type'] as String,
        ),
      );

      _setStatus('Creating answer');
      final answer = await _pc!.createAnswer();

      _setStatus('Setting local answer');
      await _pc!.setLocalDescription(answer);

      _setStatus('Waiting for ICE candidates');
      await _waitForIce();

      final local = await _pc!.getLocalDescription();

      if (local == null || local.sdp == null || local.sdp!.isEmpty) {
        throw Exception('Could not create answer.');
      }

      final answerLink = _pack({
        'kind': 'answer',
        'sdp': local.sdp,
        'type': local.type,
      });

      _link.text = answerLink;
      _setStatus('Answer ready — send it back to the inviter');

      await _shareText(answerLink, 'Nexus answer link');
    } catch (e, stackTrace) {
      debugPrint('Accept invite failed: $e');
      debugPrint('$stackTrace');
      _showError('Could not accept invite:\n$e');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _applyAnswer() async {
    final raw = _link.text.trim();

    if (_pc == null) {
      _showError('Create an invite on this device first.');
      return;
    }

    try {
      final payload = _unpack(raw);

      if (payload['kind'] != 'answer') {
        throw Exception('This is not an answer link.');
      }

      await _pc!.setRemoteDescription(
        RTCSessionDescription(
          payload['sdp'] as String,
          payload['type'] as String,
        ),
      );

      _setStatus('Answer applied — waiting for connection');
    } catch (e, stackTrace) {
      debugPrint('Apply answer failed: $e');
      debugPrint('$stackTrace');
      _showError('Could not apply answer:\n$e');
    }
  }

  // v2 compresses SDP before Base64URL encoding. It remains compatible
  // with older nexus://connect/ links created by the previous app version.
  String _pack(Map<String, dynamic> data) {
    final raw = utf8.encode(jsonEncode(data));
    final compressed = gzip.encode(raw);
    final encoded = base64Url.encode(compressed).replaceAll('=', '');
    return 'nexus://v2/$encoded';
  }

  Map<String, dynamic> _unpack(String input) {
    var value = input.trim().replaceAll(RegExp(r'\s+'), '');
    final isV2 = value.startsWith('nexus://v2/');

    if (isV2) {
      value = value.substring('nexus://v2/'.length);
    } else if (value.startsWith('nexus://connect/')) {
      value = value.substring('nexus://connect/'.length);
    }

    final bytes = base64Url.decode(base64Url.normalize(value));
    final decoded = utf8.decode(isV2 ? gzip.decode(bytes) : bytes);
    return jsonDecode(decoded) as Map<String, dynamic>;
  }

  Future<void> _showQr() async {
    final value = _link.text.trim();

    if (value.isEmpty) {
      _showError('Create or load an invite/answer first.');
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Nexus connection QR'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                color: Colors.white,
                padding: const EdgeInsets.all(12),
                child: QrImageView(
                  data: value,
                  version: QrVersions.auto,
                  size: 280,
                  errorCorrectionLevel: QrErrorCorrectLevel.L,
                  backgroundColor: Colors.white,
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Colors.black,
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: Colors.black,
                  ),
                  errorStateBuilder: (context, error) => SizedBox(
                    width: 280, height: 280,
                    child: Center(child: Text(
                      'QR could not be generated. The connection code may be too long.\n\n$error\n\nLength: ${value.length}',
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.black),
                    )),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Increase screen brightness and keep the code fully visible. '
                'If scanning fails, use Copy or Share.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _scanQr() async {
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _QrScannerPage()),
    );

    if (scanned != null && scanned.trim().isNotEmpty) {
      setState(() => _link.text = scanned.trim());
      _setStatus('QR scanned. Choose Accept Invite or Apply Answer.');
    }
  }

  Future<void> _waitForIce() async {
    // Wait up to 20 seconds for ICE gathering to complete.
    for (var i = 0; i < 80; i++) {
      final state = await _pc?.getIceGatheringState();

      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete) {
        return;
      }

      await Future.delayed(const Duration(milliseconds: 250));
    }

    debugPrint('ICE gathering did not complete within 20 seconds.');
  }

  Future<void> _shareInvite() async {
    final text = _lastInvite ?? _link.text.trim();

    if (text.isEmpty) {
      _showError('Create an invite or answer link first.');
      return;
    }

    await _shareText(text, 'Nexus invite link');
  }

  Future<void> _shareText(String text, String subject) async {
    try {
      await Share.share(text, subject: subject);
    } catch (e, stackTrace) {
      debugPrint('Share failed: $e');
      debugPrint('$stackTrace');
      _showError('Could not share the link:\n$e');
    }
  }

  Future<void> _copyLink() async {
    if (_link.text.trim().isEmpty) return;

    try {
      await Clipboard.setData(
        ClipboardData(text: _link.text.trim()),
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Link copied')),
        );
      }
    } catch (e) {
      _showError('Could not copy the link:\n$e');
    }
  }

  Future<void> _pickAndSendMedia() async {
    if (_channel?.state != RTCDataChannelState.RTCDataChannelOpen) {
      _showError('Connect to the other device before sending media.');
      return;
    }
    try {
      final picked = await _picker.pickMedia();
      if (picked == null) return;
      final file = File(picked.path);
      final bytes = await file.readAsBytes();
      if (bytes.length > _maxMediaBytes) {
        _showError('File is larger than 6 MB. Choose a smaller file.');
        return;
      }
      final name = picked.name;
      final lower = name.toLowerCase();
      final mime = lower.endsWith('.gif') ? 'image/gif'
          : (lower.endsWith('.png') ? 'image/png'
          : (lower.endsWith('.webp') ? 'image/webp'
          : (lower.endsWith('.mp4') || lower.endsWith('.m4v') ? 'video/mp4'
          : (lower.endsWith('.mov') ? 'video/quicktime' : 'image/jpeg'))));
      final id = '${DateTime.now().microsecondsSinceEpoch}';
      final encoded = base64Encode(bytes);
      final total = (encoded.length / _chunkChars).ceil();
      for (var i = 0; i < total; i++) {
        final start = i * _chunkChars;
        final end = (start + _chunkChars < encoded.length) ? start + _chunkChars : encoded.length;
        final packet = jsonEncode({'id': id, 'name': name, 'mime': mime,
          'index': i, 'total': total, 'data': encoded.substring(start, end)});
        _channel!.send(RTCDataChannelMessage('NEXUS_MEDIA:$packet'));
        await Future<void>.delayed(const Duration(milliseconds: 8));
      }
      if (!mounted) return;
      setState(() => _messages.add(_ChatMessage.media(name, mime, Uint8List.fromList(bytes), true)));
      _scrollToBottom();
    } catch (e) {
      _showError('Could not send media: $e');
    }
  }

  void _handleMediaPacket(String packetText) {
    try {
      final packet = jsonDecode(packetText) as Map<String, dynamic>;
      final id = packet['id'] as String;
      final total = packet['total'] as int;
      final index = packet['index'] as int;
      if (total < 1 || total > 1000 || index < 0 || index >= total) return;
      final incoming = _incomingMedia.putIfAbsent(id, () => _IncomingMedia(
        packet['name'] as String, packet['mime'] as String, total));
      incoming.parts[index] = packet['data'] as String;
      if (incoming.parts.length != incoming.total) return;
      final encoded = List.generate(incoming.total, (i) => incoming.parts[i] ?? '').join();
      final bytes = Uint8List.fromList(base64Decode(encoded));
      _incomingMedia.remove(id);
      if (!mounted) return;
      setState(() => _messages.add(_ChatMessage.media(incoming.name, incoming.mime, bytes, false)));
      _scrollToBottom();
    } catch (e) {
      debugPrint('Invalid media packet: $e');
    }
  }

  void _send() {
    final text = _message.text.trim();

    if (text.isEmpty) return;

    if (_channel?.state != RTCDataChannelState.RTCDataChannelOpen) {
      _showError('The peer connection is not open yet.');
      return;
    }

    _channel!.send(RTCDataChannelMessage(text));

    setState(() {
      _messages.add(_ChatMessage(text, true));
    });

    _message.clear();
    _scrollToBottom();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _setStatus(String status) {
    if (!mounted) return;
    setState(() => _status = status);
  }

  void _showError(String message) {
    if (!mounted) return;

    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Nexus'),
        content: SingleChildScrollView(
          child: Text(message),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _endConversation() async {
    final shouldEnd = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('End conversation?'),
        content: const Text('This will close the current peer connection.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('End conversation'),
          ),
        ],
      ),
    );

    if (shouldEnd != true) return;

    await _disposePeer();
    if (!mounted) return;

    setState(() {
      _status = 'Conversation ended';
      _lastInvite = null;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Conversation ended')),
    );
  }

  Future<void> _disposePeer() async {
    try {
      await _channel?.close();
    } catch (_) {}

    try {
      await _pc?.close();
    } catch (_) {}

    _channel = null;
    _pc = null;
  }

  @override
  void dispose() {
    _message.dispose();
    _link.dispose();
    _scroll.dispose();
    _disposePeer();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'NEXUS',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            Text(
              'Direct P2P prototype',
              style: TextStyle(fontSize: 12, color: Colors.white60),
            ),
          ],
        ),
        backgroundColor: const Color(0xff17212b),
        actions: [
          IconButton(
            tooltip: 'End conversation',
            onPressed: _pc == null ? null : _endConversation,
            icon: const Icon(Icons.call_end),
          ),
          IconButton(
            tooltip: 'Create invite',
            onPressed: _busy ? null : _createInvite,
            icon: const Icon(Icons.link),
          ),
        ],
      ),
      resizeToAvoidBottomInset: true,
      body: SingleChildScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: double.infinity,
              margin: const EdgeInsets.all(12),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xff17212b),
                borderRadius: BorderRadius.circular(18),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _status,
                    style: const TextStyle(color: Color(0xff8fc9ed)),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _link,
                    minLines: 2,
                    maxLines: 4,
                    decoration: const InputDecoration(
                      hintText: 'Paste invite or answer link here',
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: _busy ? null : _createInvite,
                        icon: const Icon(Icons.add_link),
                        label: const Text('Create Invite'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _busy ? null : _acceptInvite,
                        icon: const Icon(Icons.login),
                        label: const Text('Accept Invite'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _applyAnswer,
                        icon: const Icon(Icons.check_circle_outline),
                        label: const Text('Apply Answer'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _showQr,
                        icon: const Icon(Icons.qr_code),
                        label: const Text('Show QR'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _scanQr,
                        icon: const Icon(Icons.qr_code_scanner),
                        label: const Text('Scan QR'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _copyLink,
                        icon: const Icon(Icons.copy),
                        label: const Text('Copy'),
                      ),
                      OutlinedButton.icon(
                        onPressed: _shareInvite,
                        icon: const Icon(Icons.share),
                        label: const Text('Share'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Flow: A creates invite → B accepts and shares answer → A applies answer.',
                    style: TextStyle(fontSize: 12, color: Colors.white54),
                  ),
                ],
              ),
            ),
            ListView.builder(
              controller: _scroll,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              itemCount: _messages.length,
              itemBuilder: (context, index) {
                final item = _messages[index];

                return Align(
                  alignment: item.mine
                      ? Alignment.centerRight
                      : Alignment.centerLeft,
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    constraints: BoxConstraints(
                      maxWidth: MediaQuery.of(context).size.width * .78,
                    ),
                    decoration: BoxDecoration(
                      color: item.mine
                          ? const Color(0xff2b5278)
                          : const Color(0xff182533),
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: item.bytes == null
                        ? Text(item.text)
                        : _MediaBubble(message: item),
                  ),
                );
              },
            ),
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Send photo, video or GIF',
                      onPressed: _pickAndSendMedia,
                      icon: const Icon(Icons.attach_file),
                    ),
                    Expanded(
                      child: TextField(
                        controller: _message,
                        minLines: 1,
                        maxLines: 4,
                        onSubmitted: (_) => _send(),
                        decoration: const InputDecoration(
                          hintText: 'Message',
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 12,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(
                      onPressed: _send,
                      icon: const Icon(Icons.send),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatMessage {
  final String text;
  final bool mine;
  final Uint8List? bytes;
  final String? mime;
  _ChatMessage(this.text, this.mine) : bytes = null, mime = null;
  _ChatMessage.media(this.text, this.mime, this.bytes, this.mine);
}

class _IncomingMedia {
  final String name;
  final String mime;
  final int total;
  final Map<int, String> parts = {};
  _IncomingMedia(this.name, this.mime, this.total);
}

class _MediaBubble extends StatefulWidget {
  final _ChatMessage message;
  const _MediaBubble({required this.message});
  @override
  State<_MediaBubble> createState() => _MediaBubbleState();
}

class _MediaBubbleState extends State<_MediaBubble> {
  VideoPlayerController? _video;
  bool _videoFailed = false;

  @override
  void initState() { super.initState(); _prepareVideo(); }

  Future<void> _prepareVideo() async {
    final mime = widget.message.mime ?? '';
    if (!mime.startsWith('video/')) return;
    try {
      final dir = await Directory.systemTemp.createTemp('nexus_media_');
      final ext = mime == 'video/quicktime' ? 'mov' : 'mp4';
      final file = File('${dir.path}/clip.$ext');
      await file.writeAsBytes(widget.message.bytes!, flush: true);
      final controller = VideoPlayerController.file(file);
      await controller.initialize();
      if (!mounted) { await controller.dispose(); return; }
      setState(() => _video = controller);
    } catch (_) { if (mounted) setState(() => _videoFailed = true); }
  }

  @override
  void dispose() { _video?.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final bytes = widget.message.bytes!;
    final mime = widget.message.mime ?? '';
    if (mime.startsWith('video/')) {
      if (_videoFailed) return const Text('Video received (preview unavailable)');
      if (_video == null || !_video!.value.isInitialized) return const SizedBox(width: 220, height: 120, child: Center(child: CircularProgressIndicator()));
      return SizedBox(width: 240, child: Column(children: [
        AspectRatio(aspectRatio: _video!.value.aspectRatio, child: VideoPlayer(_video!)),
        IconButton(onPressed: () { setState(() { _video!.value.isPlaying ? _video!.pause() : _video!.play(); }); }, icon: Icon(_video!.value.isPlaying ? Icons.pause : Icons.play_arrow)),
        Text(widget.message.text, maxLines: 1, overflow: TextOverflow.ellipsis),
      ]));
    }
    return Column(mainAxisSize: MainAxisSize.min, children: [
      ClipRRect(borderRadius: BorderRadius.circular(10), child: Image.memory(bytes, width: 240, fit: BoxFit.contain)),
      const SizedBox(height: 4), Text(widget.message.text, maxLines: 1, overflow: TextOverflow.ellipsis),
    ]);
  }
}

class _QrScannerPage extends StatefulWidget {
  const _QrScannerPage();

  @override
  State<_QrScannerPage> createState() => _QrScannerPageState();
}

class _QrScannerPageState extends State<_QrScannerPage> {
  bool _handled = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Scan Nexus QR')),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            fit: BoxFit.cover,
            onDetect: (capture) {
              if (_handled) return;

              for (final barcode in capture.barcodes) {
                final value = barcode.rawValue?.trim();

                if (value != null && value.startsWith('nexus://')) {
                  _handled = true;
                  Navigator.of(context).pop(value);
                  return;
                }
              }
            },
            errorBuilder: (context, error, child) => Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'Camera unavailable. Check camera permission in Android settings.\n\n$error',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ),
          IgnorePointer(
            child: Center(
              child: Container(
                width: 260,
                height: 260,
                decoration: BoxDecoration(
                  border: Border.all(
                    color: Colors.lightBlueAccent,
                    width: 3,
                  ),
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
            ),
          ),
          const Positioned(
            left: 24,
            right: 24,
            bottom: 36,
            child: Text(
              'Align the entire Nexus QR code inside the frame',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                backgroundColor: Colors.black54,
                fontSize: 16,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
