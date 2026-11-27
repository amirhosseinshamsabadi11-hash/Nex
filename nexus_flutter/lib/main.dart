import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:share_plus/share_plus.dart';

void main() => runApp(const NexusApp());

class NexusApp extends StatelessWidget {
  const NexusApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Nexus Messenger',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff2aabee), brightness: Brightness.dark),
          scaffoldBackgroundColor: const Color(0xff0e1621),
          useMaterial3: true,
          inputDecorationTheme: InputDecorationTheme(
            filled: true,
            fillColor: const Color(0xff17212b),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
          ),
        ),
        home: const ChatPage(),
      );
}

class ChatPage extends StatefulWidget {
  const ChatPage({super.key});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  RTCPeerConnection? _pc;
  RTCDataChannel? _channel;
  final _message = TextEditingController();
  final _link = TextEditingController();
  final _scroll = ScrollController();
  final List<_ChatMessage> _messages = [];
  String _status = 'Not connected';
  String? _lastInvite;
  bool _busy = false;

  static const _config = {
    'iceServers': [
      {'urls': 'stun:stun.l.google.com:19302'},
    ],
  };

  Future<void> _newPeer() async {
    await _disposePeer();
    _pc = await createPeerConnection(_config);
    _pc!.onConnectionState = (state) {
      if (mounted) setState(() => _status = 'Connection: ${state.name}');
    };
    _pc!.onDataChannel = (channel) => _attachChannel(channel);
  }

  void _attachChannel(RTCDataChannel channel) {
    _channel = channel;
    channel.onDataChannelState = (state) {
      if (mounted) setState(() => _status = 'Data channel: ${state.name}');
    };
    channel.onMessage = (data) {
      if (!mounted) return;
      setState(() => _messages.add(_ChatMessage(data.text, false)));
      _scrollToBottom();
    };
  }

  Future<void> _createInvite() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _newPeer();
      final channel = await _pc!.createDataChannel('nexus-chat', RTCDataChannelInit()..ordered = true);
      _attachChannel(channel);
      final offer = await _pc!.createOffer();
      await _pc!.setLocalDescription(offer);
      await _waitForIce();
      final local = await _pc!.getLocalDescription();
      if (local == null) throw Exception('Could not create local offer.');
      _lastInvite = _pack({'kind': 'offer', 'sdp': local.sdp, 'type': local.type});
      _link.text = _lastInvite!;
      setState(() => _status = 'Invite ready — share it with your contact');
    } catch (e) {
      _showError('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _acceptInvite() async {
    final raw = _link.text.trim();
    if (raw.isEmpty) return _showError('Paste an invite link first.');
    setState(() => _busy = true);
    try {
      final payload = _unpack(raw);
      if (payload['kind'] != 'offer') throw Exception('This is not an invite link.');
      await _newPeer();
      await _pc!.setRemoteDescription(RTCSessionDescription(payload['sdp'] as String, payload['type'] as String));
      final answer = await _pc!.createAnswer();
      await _pc!.setLocalDescription(answer);
      await _waitForIce();
      final local = await _pc!.getLocalDescription();
      if (local == null) throw Exception('Could not create answer.');
      final answerLink = _pack({'kind': 'answer', 'sdp': local.sdp, 'type': local.type});
      _link.text = answerLink;
      setState(() => _status = 'Answer ready — send it back to the inviter');
      await _shareText(answerLink, 'Nexus answer link');
    } catch (e) {
      _showError('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _applyAnswer() async {
    final raw = _link.text.trim();
    if (_pc == null) return _showError('Create an invite on this device first.');
    try {
      final payload = _unpack(raw);
      if (payload['kind'] != 'answer') throw Exception('This is not an answer link.');
      await _pc!.setRemoteDescription(RTCSessionDescription(payload['sdp'] as String, payload['type'] as String));
      setState(() => _status = 'Answer applied — waiting for connection');
    } catch (e) {
      _showError('$e');
    }
  }

  String _pack(Map<String, dynamic> data) => 'nexus://connect/${base64Url.encode(utf8.encode(jsonEncode(data))).replaceAll('=', '')}';

  Map<String, dynamic> _unpack(String input) {
    var value = input;
    if (value.startsWith('nexus://connect/')) value = value.substring('nexus://connect/'.length);
    value = value.replaceAll(RegExp(r'\s+'), '');
    final decoded = utf8.decode(base64Url.decode(base64Url.normalize(value)));
    return jsonDecode(decoded) as Map<String, dynamic>;
  }

  Future<void> _waitForIce() async {
    // Wait briefly for ICE gathering; manual-link SDP must include gathered candidates.
    for (var i = 0; i < 80; i++) {
      final state = await _pc?.getIceGatheringState();
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete) return;
      await Future.delayed(const Duration(milliseconds: 250));
    }
  }

  Future<void> _shareInvite() async {
    final text = _lastInvite ?? _link.text.trim();
    if (text.isEmpty) return _showError('Create an invite or answer link first.');
    await _shareText(text, 'Nexus invite link');
  }

  Future<void> _shareText(String text, String subject) async {
    await Share.share(text, subject: subject);
  }

  Future<void> _copyLink() async {
    if (_link.text.trim().isEmpty) return;
    await Clipboard.setData(ClipboardData(text: _link.text.trim()));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Link copied')));
  }

  void _send() {
    final text = _message.text.trim();
    if (text.isEmpty) return;
    if (_channel?.state != RTCDataChannelState.RTCDataChannelOpen) {
      _showError('The peer connection is not open yet.');
      return;
    }
    _channel!.send(RTCDataChannelMessage(text));
    setState(() => _messages.add(_ChatMessage(text, true)));
    _message.clear();
    _scrollToBottom();
  }

  void _scrollToBottom() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.animateTo(_scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 180), curve: Curves.easeOut);
      });

  void _showError(String message) => showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(title: const Text('Nexus'), content: Text(message), actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('OK'))]),
      );

  Future<void> _disposePeer() async {
    try { await _channel?.close(); } catch (_) {}
    try { await _pc?.close(); } catch (_) {}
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
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('NEXUS', style: TextStyle(fontWeight: FontWeight.bold)), Text('Direct P2P prototype', style: TextStyle(fontSize: 12, color: Colors.white60))]),
          backgroundColor: const Color(0xff17212b),
          actions: [IconButton(tooltip: 'Create invite', onPressed: _busy ? null : _createInvite, icon: const Icon(Icons.link)),],
        ),
        body: Column(children: [
          Container(
            width: double.infinity,
            margin: const EdgeInsets.all(12),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: const Color(0xff17212b), borderRadius: BorderRadius.circular(18)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(_status, style: const TextStyle(color: Color(0xff8fc9ed))),
              const SizedBox(height: 10),
              TextField(controller: _link, minLines: 2, maxLines: 4, decoration: const InputDecoration(hintText: 'Paste invite or answer link here')),
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                FilledButton.icon(onPressed: _busy ? null : _createInvite, icon: const Icon(Icons.add_link), label: const Text('Create Invite')),
                OutlinedButton.icon(onPressed: _busy ? null : _acceptInvite, icon: const Icon(Icons.login), label: const Text('Accept Invite')),
                OutlinedButton.icon(onPressed: _applyAnswer, icon: const Icon(Icons.check_circle_outline), label: const Text('Apply Answer')),
                OutlinedButton.icon(onPressed: _copyLink, icon: const Icon(Icons.copy), label: const Text('Copy')),
                OutlinedButton.icon(onPressed: _shareInvite, icon: const Icon(Icons.share), label: const Text('Share')),
              ]),
              const SizedBox(height: 6),
              const Text('Flow: A creates invite → B accepts and shares answer → A applies answer.', style: TextStyle(fontSize: 12, color: Colors.white54)),
            ]),
          ),
          Expanded(child: ListView.builder(controller: _scroll, padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8), itemCount: _messages.length, itemBuilder: (context, index) {
            final item = _messages[index];
            return Align(alignment: item.mine ? Alignment.centerRight : Alignment.centerLeft, child: Container(
              margin: const EdgeInsets.symmetric(vertical: 4), padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * .78),
              decoration: BoxDecoration(color: item.mine ? const Color(0xff2b5278) : const Color(0xff182533), borderRadius: BorderRadius.circular(18)),
              child: Text(item.text),
            ));
          })),
          SafeArea(child: Padding(padding: const EdgeInsets.fromLTRB(12, 8, 12, 12), child: Row(children: [
            Expanded(child: TextField(controller: _message, minLines: 1, maxLines: 4, onSubmitted: (_) => _send(), decoration: const InputDecoration(hintText: 'Message', contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 12)))),
            const SizedBox(width: 8),
            IconButton.filled(onPressed: _send, icon: const Icon(Icons.send)),
          ]))),
        ]),
      );
}

class _ChatMessage {
  final String text;
  final bool mine;
  _ChatMessage(this.text, this.mine);
}
