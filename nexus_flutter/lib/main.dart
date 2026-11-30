import 'dart:convert';
import 'dart:io' show gzip, File, Directory;
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:video_player/video_player.dart';
import 'package:audioplayers/audioplayers.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:share_plus/share_plus.dart';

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
      _showError('Connect to the other device before sending files.');
      return;
    }
    try {
      final result = await FilePicker.platform.pickFiles(withData: true);
      if (result == null || result.files.isEmpty) return;
      final picked = result.files.single;
      final bytes = picked.bytes;
      if (bytes == null) {
        _showError('Could not read this file. Try selecting it again.');
        return;
      }
      final name = picked.name;
      final mime = _mimeForExtension(name.contains('.') ? name.split('.').last.toLowerCase() : '');
      final id = DateTime.now().microsecondsSinceEpoch.toString();
      final encoded = base64Encode(bytes);
      final total = (encoded.length / _chunkChars).ceil();
      final message = _ChatMessage.transfer(name, mime, true, totalBytes: bytes.length);
      if (mounted) setState(() => _messages.add(message));
      _scrollToBottom();
      for (var i = 0; i < total; i++) {
        final start = i * _chunkChars;
        final end = (start + _chunkChars < encoded.length) ? start + _chunkChars : encoded.length;
        final packet = jsonEncode({'id': id, 'name': name, 'mime': mime,
          'index': i, 'total': total, 'size': bytes.length, 'data': encoded.substring(start, end)});
        _channel!.send(RTCDataChannelMessage('NEXUS_MEDIA:$packet'));
        message.progress = (i + 1) / total;
        message.remainingBytes = ((total - i - 1) / total * bytes.length).ceil();
        if (mounted) setState(() {});
        await Future<void>.delayed(const Duration(milliseconds: 8));
      }
      message.bytes = Uint8List.fromList(bytes);
      message.progress = 1;
      message.remainingBytes = 0;
      message.complete = true;
      if (mounted) setState(() {});
    } catch (e) {
      _showError('Could not send file: $e');
    }
  }

  Future<void> _downloadMessage(_ChatMessage message) async {
    final bytes = message.bytes;
    if (bytes == null) {
      _showError('The file has not finished downloading yet.');
      return;
    }
    try {
      final saved = await FilePicker.platform.saveFile(fileName: message.text, bytes: bytes);
      if (saved != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('File saved')));
      }
    } catch (e) {
      _showError('Could not save file: $e');
    }
  }

  String _mimeForExtension(String ext) {
    const known = <String, String>{
      'jpg':'image/jpeg','jpeg':'image/jpeg','png':'image/png','gif':'image/gif','webp':'image/webp',
      'bmp':'image/bmp','heic':'image/heic','mp4':'video/mp4','m4v':'video/mp4','mov':'video/quicktime',
      'webm':'video/webm','mp3':'audio/mpeg','m4a':'audio/mp4','wav':'audio/wav','ogg':'audio/ogg',
      'opus':'audio/opus','aac':'audio/aac','flac':'audio/flac','pdf':'application/pdf','txt':'text/plain',
      'json':'application/json','zip':'application/zip','doc':'application/msword',
      'docx':'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
      'xls':'application/vnd.ms-excel','xlsx':'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      'ppt':'application/vnd.ms-powerpoint','pptx':'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    };
    return known[ext] ?? 'application/octet-stream';
  }

  void _handleMediaPacket(String packetText) {
    try {
      final packet = jsonDecode(packetText) as Map<String, dynamic>;
      final id = packet['id'] as String;
      final total = packet['total'] as int;
      final index = packet['index'] as int;
      if (total < 1 || index < 0 || index >= total) return;
      final incoming = _incomingMedia.putIfAbsent(id, () {
        final message = _ChatMessage.transfer(packet['name'] as String, packet['mime'] as String, false,
          totalBytes: (packet['size'] as int?) ?? 0);
        if (mounted) setState(() => _messages.add(message));
        return _IncomingMedia(message, total);
      });
      incoming.parts[index] = packet['data'] as String;
      incoming.message.progress = incoming.parts.length / incoming.total;
      final totalBytes = incoming.message.totalBytes;
      incoming.message.remainingBytes = ((1 - incoming.message.progress) * totalBytes).ceil();
      if (mounted) setState(() {});
      if (incoming.parts.length != incoming.total) return;
      final encoded = List.generate(incoming.total, (i) => incoming.parts[i] ?? '').join();
      final bytes = Uint8List.fromList(base64Decode(encoded));
      _incomingMedia.remove(id);
      incoming.message.bytes = bytes;
      incoming.message.progress = 1;
      incoming.message.remainingBytes = 0;
      incoming.message.complete = true;
      if (mounted) setState(() {});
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
                        : _MediaBubble(message: item, onDownload: () => _downloadMessage(item)),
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
                      tooltip: 'Send any file',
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
  Uint8List? bytes;
  final String? mime;
  double progress;
  int remainingBytes;
  final int totalBytes;
  bool complete;

  _ChatMessage(this.text, this.mine)
      : bytes = null, mime = null, progress = 1, remainingBytes = 0, totalBytes = 0, complete = true;

  _ChatMessage.transfer(this.text, this.mime, this.mine, {required this.totalBytes})
      : bytes = null, progress = 0, remainingBytes = totalBytes, complete = false;
}

class _IncomingMedia {
  final _ChatMessage message;
  final int total;
  final Map<int, String> parts = {};
  _IncomingMedia(this.message, this.total);
}

class _MediaBubble extends StatefulWidget {
  final _ChatMessage message;
  final VoidCallback onDownload;
  const _MediaBubble({required this.message, required this.onDownload});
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
        Row(children: [Expanded(child: Text(widget.message.text, maxLines: 1, overflow: TextOverflow.ellipsis)), IconButton(tooltip: 'Download', onPressed: widget.onDownload, icon: const Icon(Icons.download))]),
      ]));
    }
    if (mime.startsWith('image/')) {
      return Column(mainAxisSize: MainAxisSize.min, children: [
        ClipRRect(borderRadius: BorderRadius.circular(10), child: Image.memory(bytes, width: 240, fit: BoxFit.contain)),
        const SizedBox(height: 4), Row(children: [Expanded(child: Text(widget.message.text, maxLines: 1, overflow: TextOverflow.ellipsis)), IconButton(tooltip: 'Download', onPressed: widget.onDownload, icon: const Icon(Icons.download))]),
      ]);
    }
    return SizedBox(width: 240, child: Row(children: [
      Icon(mime.startsWith('audio/') ? Icons.audio_file : Icons.insert_drive_file),
      const SizedBox(width: 8), Expanded(child: Text(widget.message.text, maxLines: 2, overflow: TextOverflow.ellipsis)),
      Text('${(bytes.length / 1024).toStringAsFixed(0)} KB', style: const TextStyle(fontSize: 11)),
      IconButton(tooltip: 'Download', onPressed: widget.onDownload, icon: const Icon(Icons.download)),
    ]));
  }
}

