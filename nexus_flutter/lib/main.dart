import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:app_links/app_links.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:share_plus/share_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:video_player/video_player.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:record/record.dart';
import 'identity/nexus_identity_page.dart';

void main() => runApp(const NexusApp());

class NexusApp extends StatelessWidget {
  const NexusApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Nexus Messenger', debugShowCheckedModeBanner: false,
    theme: ThemeData(useMaterial3: true, brightness: Brightness.dark,
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff2aabee), brightness: Brightness.dark),
      scaffoldBackgroundColor: const Color(0xff0e1621)),
    home: const BootstrapPage());
}

class LocalStore {
  static Database? _db;
  static Future<Database> get db async {
    if (_db != null) return _db!;
    final path = '${await getDatabasesPath()}/nexus_local.db';
    _db = await openDatabase(path, version: 5, onCreate: (d, v) async {
      await d.execute('CREATE TABLE profile (id INTEGER PRIMARY KEY, name TEXT NOT NULL, avatar TEXT)');
      await d.execute('CREATE TABLE chats (id TEXT PRIMARY KEY, name TEXT NOT NULL, created INTEGER NOT NULL, invite TEXT)');
      await d.execute('CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, chatId TEXT NOT NULL, body TEXT NOT NULL, mine INTEGER NOT NULL, created INTEGER NOT NULL, replyBody TEXT, edited INTEGER NOT NULL DEFAULT 0, reaction TEXT)');
      await d.execute('CREATE TABLE transfers (id TEXT PRIMARY KEY, chatId TEXT NOT NULL, name TEXT NOT NULL, size INTEGER NOT NULL, mine INTEGER NOT NULL, sourcePath TEXT, tempPath TEXT, receivedBytes INTEGER NOT NULL DEFAULT 0, totalChunks INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL, updated INTEGER NOT NULL)');
      await d.insert('profile', {'id': 1, 'name': 'Nexus User', 'avatar': null});
    }, onUpgrade: (d, oldVersion, newVersion) async {
      if (oldVersion < 2) await d.execute('ALTER TABLE messages ADD COLUMN replyBody TEXT');
      if (oldVersion < 3) await d.execute('ALTER TABLE profile ADD COLUMN avatar TEXT');
      if (oldVersion < 4) {
        await d.execute('ALTER TABLE messages ADD COLUMN edited INTEGER NOT NULL DEFAULT 0');
        await d.execute('ALTER TABLE messages ADD COLUMN reaction TEXT');
      }
      if (oldVersion < 5) {
        await d.execute('CREATE TABLE transfers (id TEXT PRIMARY KEY, chatId TEXT NOT NULL, name TEXT NOT NULL, size INTEGER NOT NULL, mine INTEGER NOT NULL, sourcePath TEXT, tempPath TEXT, receivedBytes INTEGER NOT NULL DEFAULT 0, totalChunks INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL, updated INTEGER NOT NULL)');
      }
    });
    return _db!;
  }
  static Future<Map<String,Object?>> profileData() async => (await (await db).query('profile', where: 'id=1')).first;
  static Future<String> profile() async => (await profileData())['name'] as String;
  static Future<void> setProfile(String name, String? avatar) async => (await db).update('profile', {'name': name, 'avatar': avatar}, where: 'id=1');
  static Future<List<Map<String,Object?>>> chats() async => (await db).rawQuery('SELECT c.*, (SELECT body FROM messages m WHERE m.chatId=c.id ORDER BY m.created DESC LIMIT 1) lastMessage, (SELECT created FROM messages m WHERE m.chatId=c.id ORDER BY m.created DESC LIMIT 1) lastTime FROM chats c ORDER BY COALESCE(lastTime,c.created) DESC');
  static Future<void> addChat(String id, String name, {String? invite}) async => (await db).insert('chats', {'id':id,'name':name,'created':DateTime.now().millisecondsSinceEpoch,'invite':invite}, conflictAlgorithm: ConflictAlgorithm.replace);
  static Future<void> renameChat(String id,String name) async => (await db).update('chats', {'name':name},where:'id=?',whereArgs:[id]);
  static Future<List<Map<String,Object?>>> messages(String id) async => (await db).query('messages',where:'chatId=?',whereArgs:[id],orderBy:'created');
  static Future<int> addMessage(String chatId,String body,bool mine,{String? replyBody}) async => (await db).insert('messages', {'chatId':chatId,'body':body,'mine':mine?1:0,'created':DateTime.now().millisecondsSinceEpoch,'replyBody':replyBody,'edited':0,'reaction':null});
  static Future<void> editMessage(int id,String body) async => (await db).update('messages',{'body':body,'edited':1},where:'id=?',whereArgs:[id]);
  static Future<void> deleteMessage(int id) async => (await db).delete('messages',where:'id=?',whereArgs:[id]);
  static Future<void> reactMessage(int id,String? reaction) async => (await db).update('messages',{'reaction':reaction},where:'id=?',whereArgs:[id]);
  static Future<void> saveTransfer(Map<String,Object?> row) async {
    await (await db).insert('transfers', row, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  static Future<void> updateTransfer(String id, Map<String,Object?> values) async {
    await (await db).update('transfers', values, where: 'id=?', whereArgs: [id]);
  }
  static Future<List<Map<String,Object?>>> transfers(String chatId) async =>
      (await db).query('transfers', where: 'chatId=?', whereArgs: [chatId], orderBy: 'updated');
  static Future<void> removeTransfer(String id) async =>
      (await db).delete('transfers', where: 'id=?', whereArgs: [id]);

  static Future<Map<String,dynamic>> export() async {
    final d=await db;
    return {'format':'nexus-local-backup-v1','profile':await profileData(),'chats':await d.query('chats'),'messages':await d.query('messages')};
  }
  static Future<void> restore(Map<String,dynamic> data) async {
    if(data['format']!='nexus-local-backup-v1') throw Exception('Unsupported backup format');
    final d=await db;
    await d.transaction((t) async {
      await t.delete('messages'); await t.delete('chats');
      final p=data['profile'];
      if(p is Map){await t.update('profile',{'name':p['name']??'Nexus User','avatar':p['avatar']},where:'id=1');}
      else {await t.update('profile',{'name':p??'Nexus User'},where:'id=1');}
      for(final c in (data['chats'] as List)) { await t.insert('chats',Map<String,Object?>.from(c as Map),conflictAlgorithm:ConflictAlgorithm.replace); }
      for(final m in (data['messages'] as List)) { final row=Map<String,Object?>.from(m as Map)..remove('id'); await t.insert('messages',row); }
    });
  }
}

class BootstrapPage extends StatefulWidget { const BootstrapPage({super.key}); @override State<BootstrapPage> createState()=>_BootstrapPageState(); }
class _BootstrapPageState extends State<BootstrapPage> {
  final AppLinks _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSubscription;
  StreamSubscription<List<SharedMediaFile>>? _sharedFilesSubscription;
  bool _openingLink = false;

  @override
  void initState() {
    super.initState();
    _linkSubscription = _appLinks.uriLinkStream.listen(
      _handleIncomingUri,
      onError: (Object error) => debugPrint('Nexus deep-link error: $error'),
    );
    _sharedFilesSubscription = ReceiveSharingIntent.instance.getMediaStream().listen(
      _handleIncomingSharedFiles,
      onError: (Object error) => debugPrint('Nexus shared-file error: $error'),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        final initial = await _appLinks.getInitialLink();
        if (initial != null) await _handleIncomingUri(initial);
      } catch (e) {
        debugPrint('Nexus initial-link error: $e');
      }
      try {
        final initialFiles = await ReceiveSharingIntent.instance.getInitialMedia();
        if (initialFiles.isNotEmpty) {
          await _handleIncomingSharedFiles(initialFiles);
          ReceiveSharingIntent.instance.reset();
        }
      } catch (e) {
        debugPrint('Nexus initial shared-file error: $e');
      }
    });
  }

  Future<void> _handleIncomingSharedFiles(List<SharedMediaFile> files) async {
    if (_openingLink || !mounted) return;
    for (final shared in files) {
      final path = shared.path;
      if (!path.toLowerCase().split('?').first.endsWith('.nexus')) continue;
      try {
        final file = File(path);
        if (!await file.exists()) {
          throw Exception('Shared .nexus file is not accessible');
        }
        final bytes = await file.readAsBytes();
        if (bytes.isEmpty) throw const FormatException('Empty .nexus file');
        Map<String, dynamic> packet;
        try {
          packet = jsonDecode(utf8.decode(gzip.decode(bytes))) as Map<String, dynamic>;
        } catch (_) {
          packet = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
        }
        final kind = packet['kind'];
        if (kind != 'offer' && kind != 'answer') {
          throw const FormatException('Unsupported Nexus configuration');
        }
        final encoded = base64Url.encode(bytes).replaceAll('=', '');
        final host = kind == 'offer' ? 'invite' : 'answer';
        await _handleIncomingUri(Uri.parse('nexus://$host/$encoded'));
        return;
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Could not open .nexus file: $e')),
          );
        }
        return;
      }
    }
  }

  Future<void> _handleIncomingUri(Uri uri) async {
    if (_openingLink || !mounted) return;
    if (uri.scheme != 'nexus' || !['invite', 'answer'].contains(uri.host)) return;
    _openingLink = true;
    try {
      final encoded = uri.pathSegments.isEmpty ? '' : uri.pathSegments.first;
      if (encoded.isEmpty) throw const FormatException('Empty Nexus link');
      final bytes = base64Url.decode(base64Url.normalize(encoded));
      Map<String, dynamic> packet;
      try {
        packet = jsonDecode(utf8.decode(gzip.decode(bytes))) as Map<String, dynamic>;
      } catch (_) {
        packet = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      }
      final expectedKind = uri.host == 'invite' ? 'offer' : 'answer';
      if (packet['kind'] != expectedKind) throw FormatException('This is not a Nexus ${uri.host}');
      String chatId;
      String name;
      if (expectedKind == 'answer') {
        final sessionId = packet['sid'] as String?;
        final existingChatId = sessionId == null ? null : _ConversationPageState._sessionChats[sessionId];
        if (existingChatId == null) {
          throw Exception('This answer belongs to an invite session that is not active on this device. Recreate the invite and request a new answer.');
        }
        final chats = await LocalStore.chats();
        final existing = chats.where((c) => c['id'] == existingChatId).toList();
        if (existing.isEmpty) throw Exception('Original conversation was not found');
        chatId = existingChatId;
        name = existing.first['name'] as String;
      } else {
        final profile = packet['p'];
        name = profile is Map && profile['n'] is String && (profile['n'] as String).trim().isNotEmpty
            ? (profile['n'] as String).trim()
            : 'Nexus contact';
        chatId = 'link_${DateTime.now().microsecondsSinceEpoch}';
        await LocalStore.addChat(chatId, name, invite: uri.toString());
      }
      if (!mounted) return;
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => ConversationPage(
          chatId: chatId,
          chatName: name,
          initialConfig: 'nexus://v2/$encoded',
        ),
      ));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open Nexus link: $e')),
      );
    } finally {
      _openingLink = false;
    }
  }

  @override
  void dispose() {
    _linkSubscription?.cancel();
    _sharedFilesSubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<String>(
    future: LocalStore.profile(),
    builder: (c, s) {
      if (!s.hasData) return const Scaffold(body: Center(child: CircularProgressIndicator()));
      return const ChatListPage();
    },
  );
}

class ChatListPage extends StatefulWidget {
  const ChatListPage({super.key});
  @override
  State<ChatListPage> createState() => _ChatListPageState();
}

class _ChatListPageState extends State<ChatListPage> {
  Future<List<Map<String, Object?>>>? _future;
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _reload();
    _search.addListener(() => setState(() => _query = _search.text.trim().toLowerCase()));
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _reload() {
    _future = LocalStore.chats();
    if (mounted) setState(() {});
  }

  Future<void> _profile() async {
    final current = await LocalStore.profileData();
    final ctrl = TextEditingController(text: current['name'] as String? ?? 'Nexus User');
    String? avatar = current['avatar'] as String?;
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Edit profile'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                onTap: () async {
                  final picked = await FilePicker.platform.pickFiles(type: FileType.image, withData: true);
                  if (picked == null) return;
                  final bytes = picked.files.single.bytes;
                  if (bytes == null) return;
                  try {
                    final codec = await ui.instantiateImageCodec(bytes, targetWidth: 96, targetHeight: 96);
                    final frame = await codec.getNextFrame();
                    final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
                    if (data != null) setDialogState(() => avatar = base64Encode(data.buffer.asUint8List()));
                    codec.dispose();
                    frame.image.dispose();
                  } catch (_) {
                    _snack('Could not process profile image');
                  }
                },
                child: CircleAvatar(
                  radius: 42,
                  backgroundImage: avatar == null ? null : MemoryImage(base64Decode(avatar!)),
                  child: avatar == null ? const Icon(Icons.camera_alt_outlined, size: 28) : null,
                ),
              ),
              const SizedBox(height: 16),
              TextField(controller: ctrl, autofocus: true, decoration: const InputDecoration(labelText: 'Your name')),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(onPressed: () => setDialogState(() => avatar = null), child: const Text('Remove photo')),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (result == true && ctrl.text.trim().isNotEmpty) {
      await LocalStore.setProfile(ctrl.text.trim(), avatar);
      if (mounted) setState(() {});
    }
    ctrl.dispose();
  }

  Future<void> _newChat() async {
    final nameCtrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('New message'),
        content: TextField(controller: nameCtrl, autofocus: true, decoration: const InputDecoration(hintText: 'Contact name')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, nameCtrl.text.trim()), child: const Text('Create')),
        ],
      ),
    );
    nameCtrl.dispose();
    if (name == null || name.isEmpty) return;
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    await LocalStore.addChat(id, name);
    _reload();
    if (!mounted) return;
    await Navigator.push(context, MaterialPageRoute(builder: (_) => ConversationPage(chatId: id, chatName: name)));
    _reload();
  }

  Future<void> _backup() async {
    try {
      final data = await LocalStore.export();
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}/nexus-backup-${DateTime.now().millisecondsSinceEpoch}.json');
      await f.writeAsString(jsonEncode(data));
      await Share.shareXFiles([XFile(f.path)], text: 'Nexus local backup');
    } catch (e) {
      _snack('Backup failed: $e');
    }
  }

  Future<void> _restore() async {
    try {
      final r = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: ['json'], withData: true);
      if (r == null) return;
      final bytes = r.files.single.bytes;
      if (bytes == null) throw Exception('Could not read backup');
      final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      await LocalStore.restore(data);
      _reload();
      _snack('Backup restored');
    } catch (e) {
      _snack('Restore failed: $e');
    }
  }

  void _snack(String s) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
  }

  Widget _avatar(String name, {double radius = 27}) {
    final colors = <Color>[
      const Color(0xff579bd8), const Color(0xffe08a55), const Color(0xff8e83cf),
      const Color(0xff55a99a), const Color(0xffc16f91), const Color(0xff8b9d58),
    ];
    final index = name.codeUnits.fold<int>(0, (a, b) => a + b) % colors.length;
    return CircleAvatar(
      radius: radius,
      backgroundColor: colors[index],
      child: Text(name.trim().isEmpty ? '?' : name.trim()[0].toUpperCase(),
          style: TextStyle(color: Colors.white, fontSize: radius * .82, fontWeight: FontWeight.w500)),
    );
  }

  String _timeLabel(Object? value) {
    if (value is! int) return '';
    final date = DateTime.fromMillisecondsSinceEpoch(value);
    final now = DateTime.now();
    if (date.year == now.year && date.month == now.month && date.day == now.day) {
      return '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
    }
    if (now.difference(date).inDays < 7) {
      const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
      return days[date.weekday - 1];
    }
    return '${date.day}/${date.month}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      backgroundColor: const Color(0xff0e1621),
      appBar: AppBar(
        backgroundColor: const Color(0xff17212b),
        surfaceTintColor: Colors.transparent,
        titleSpacing: 18,
        title: const Text('Nexus', style: TextStyle(fontSize: 21, fontWeight: FontWeight.w600)),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'profile') _profile();
              if (v == 'backup') _backup();
              if (v == 'restore') _restore();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'profile', child: ListTile(leading: Icon(Icons.person_outline), title: Text('My profile'), contentPadding: EdgeInsets.zero)),
              PopupMenuItem(value: 'backup', child: ListTile(leading: Icon(Icons.backup_outlined), title: Text('Back up chats'), contentPadding: EdgeInsets.zero)),
              PopupMenuItem(value: 'restore', child: ListTile(leading: Icon(Icons.settings_backup_restore), title: Text('Restore backup'), contentPadding: EdgeInsets.zero)),
            ],
          ),
        ],
      ),
      drawer: Drawer(
        backgroundColor: const Color(0xff17212b),
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FutureBuilder<Map<String, Object?>>(
                future: LocalStore.profileData(),
                builder: (context, snapshot) {
                  final p = snapshot.data;
                  final name = p?['name'] as String? ?? 'Nexus User';
                  final avatar = p?['avatar'] as String?;
                  return Container(
                    height: 160,
                    padding: const EdgeInsets.all(18),
                    color: const Color(0xff2b5278),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.end, children: [
                      CircleAvatar(radius: 27, backgroundImage: avatar == null ? null : MemoryImage(base64Decode(avatar)), child: avatar == null ? const Icon(Icons.person) : null),
                      const SizedBox(height: 10),
                      Text(name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                      const Text('Nexus Messenger', style: TextStyle(fontSize: 12, color: Colors.white70)),
                    ]),
                  );
                },
              ),
              ListTile(leading: const Icon(Icons.person_outline), title: const Text('My profile'), onTap: () { Navigator.pop(context); _profile(); }),
              ListTile(leading: const Icon(Icons.fingerprint), title: const Text('Nexus identity'), onTap: () { Navigator.pop(context); Navigator.push(context, MaterialPageRoute(builder: (_) => const NexusIdentityPage())); }),
              ListTile(leading: const Icon(Icons.group_outlined), title: const Text('Contacts'), onTap: () => Navigator.pop(context)),
              ListTile(leading: const Icon(Icons.bookmark_border), title: const Text('Saved messages'), onTap: () => Navigator.pop(context)),
              const Divider(),
              ListTile(leading: const Icon(Icons.backup_outlined), title: const Text('Back up chats'), onTap: () { Navigator.pop(context); _backup(); }),
              ListTile(leading: const Icon(Icons.settings_backup_restore), title: const Text('Restore backup'), onTap: () { Navigator.pop(context); _restore(); }),
            ],
          ),
        ),
      ),
      floatingActionButton: FloatingActionButton(
        backgroundColor: const Color(0xff2aabee),
        foregroundColor: Colors.white,
        onPressed: _newChat,
        child: const Icon(Icons.edit),
      ),
      body: Column(
        children: [
          Container(
            color: const Color(0xff17212b),
            padding: const EdgeInsets.fromLTRB(12, 5, 12, 10),
            child: TextField(
              controller: _search,
              decoration: InputDecoration(
                hintText: 'Search',
                prefixIcon: const Icon(Icons.search, size: 21),
                suffixIcon: _query.isEmpty ? null : IconButton(icon: const Icon(Icons.close), onPressed: _search.clear),
                filled: true,
                fillColor: const Color(0xff242f3d),
                contentPadding: const EdgeInsets.symmetric(vertical: 0),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
              ),
            ),
          ),
          Expanded(
            child: FutureBuilder<List<Map<String, Object?>>>(
              future: _future,
              builder: (context, snapshot) {
                if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
                final chats = snapshot.data!.where((chat) {
                  final name = (chat['name'] as String).toLowerCase();
                  final last = (chat['lastMessage'] as String? ?? '').toLowerCase();
                  return _query.isEmpty || name.contains(_query) || last.contains(_query);
                }).toList();
                if (chats.isEmpty) {
                  return Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Icon(_query.isEmpty ? Icons.forum_outlined : Icons.search_off, size: 54, color: Colors.white30),
                      const SizedBox(height: 12),
                      Text(_query.isEmpty ? 'No conversations yet' : 'No results found', style: theme.textTheme.titleMedium?.copyWith(color: Colors.white70)),
                      if (_query.isEmpty) const Padding(
                        padding: EdgeInsets.only(top: 6),
                        child: Text('Tap the compose button to start a chat', style: TextStyle(color: Colors.white38)),
                      ),
                    ]),
                  );
                }
                return ListView.separated(
                  itemCount: chats.length,
                  separatorBuilder: (_, __) => const Divider(height: 1, indent: 82, color: Color(0xff202b36)),
                  itemBuilder: (context, i) {
                    final chat = chats[i];
                    final name = chat['name'] as String;
                    final last = chat['lastMessage'] as String? ?? 'Tap to open conversation';
                    final time = _timeLabel(chat['lastTime'] ?? chat['created']);
                    return InkWell(
                      onTap: () async {
                        await Navigator.push(context, MaterialPageRoute(builder: (_) => ConversationPage(chatId: chat['id'] as String, chatName: name)));
                        _reload();
                      },
                      onLongPress: () async {
                        final ctrl = TextEditingController(text: name);
                        final n = await showDialog<String>(
                          context: context,
                          builder: (c) => AlertDialog(
                            title: const Text('Edit chat name'),
                            content: TextField(controller: ctrl),
                            actions: [
                              TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
                              FilledButton(onPressed: () => Navigator.pop(c, ctrl.text.trim()), child: const Text('Save')),
                            ],
                          ),
                        );
                        ctrl.dispose();
                        if (n != null && n.isNotEmpty) {
                          await LocalStore.renameChat(chat['id'] as String, n);
                          _reload();
                        }
                      },
                      child: SizedBox(
                        height: 76,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
                          child: Row(
                            children: [
                              _avatar(name, radius: 28),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(children: [
                                      Expanded(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: Color(0xfff5f5f5)))),
                                      Text(time, style: const TextStyle(fontSize: 12, color: Color(0xff7f91a4))),
                                    ]),
                                    const SizedBox(height: 5),
                                    Text(last, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, color: Color(0xff8b9bab))),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class ConversationPage extends StatefulWidget {final String chatId,chatName;final String? initialConfig;const ConversationPage({super.key,required this.chatId,required this.chatName,this.initialConfig});@override State<ConversationPage> createState()=>_ConversationPageState();}
class _ConversationPageState extends State<ConversationPage>{
  static final Map<String, _ChatConnection> _connections = {};
  static final Map<String, String> _sessionChats = {};
  RTCPeerConnection? _pc;RTCDataChannel? _dc; final Map<String,_IncomingTransfer> _incoming={}; final Map<String,Uint8List> _pendingOutgoing={}; final List<_TransferMessage> _transfers=[]; static const int _chunkChars=12000;final _input=TextEditingController();final _link=TextEditingController();final _scroll=ScrollController();final _messageSearch=TextEditingController();bool _searchingMessages=false;String _messageQuery='';List<Map<String,Object?>> _messages=[];String _status='Not connected';bool _busy=false; String? _replyTo; _TransferMessage? _activeAudio; final AudioPlayer _topPlayer=AudioPlayer(); bool _topPlaying=false;int _hostCandidates=0, _srflxCandidates=0, _relayCandidates=0, _otherCandidates=0;
  final AudioRecorder _recorder = AudioRecorder();
  bool _recordingVoice = false;
  DateTime? _recordingStarted;
  MediaStream? _localAudioStream;
  bool _callActive = false;
  bool _callMuted = false;
  Map<String, dynamic>? _pendingCallOffer;
  bool _incomingCallDialogOpen = false;
  String? _activeCallId;
  String _iceState='new', _gatheringState='new', _connectionState='new';
  static const Map<String, dynamic> _config = {
    'iceServers': [
      {'urls': 'stun:stun.l.google.com:19302'},
      {'urls': 'stun:stun.cloudflare.com:3478'},
      {'urls': 'stun:global.stun.twilio.com:3478'},
    ],
    'iceTransportPolicy': 'all',
    'bundlePolicy': 'max-bundle',
    'rtcpMuxPolicy': 'require',
  };
 @override void initState(){super.initState(); if(widget.initialConfig!=null){_link.text=widget.initialConfig!; _status='Configuration loaded from Nexus link';} final saved=_connections[widget.chatId]; if(saved!=null){_pc=saved.pc;_dc=saved.dc;if(_dc!=null)_attach(_dc!);_status='Connection retained';} _load();}
 Future<void> _restoreTransferQueue() async {
  try {
    final rows=await LocalStore.transfers(widget.chatId);
    for(final r in rows){
      final item=_TransferMessage(r['name'] as String,r['size'] as int,(r['mine'] as int)==1)
        ..id=r['id'] as String
        ..sourcePath=r['sourcePath'] as String?
        ..filePath=r['tempPath'] as String?
        ..sentBytes=r['receivedBytes'] as int
        ..progress=(r['size'] as int)>0 ? ((r['receivedBytes'] as int)/(r['size'] as int)).clamp(0.0,1.0).toDouble() : 0
        ..queued=true;
      if(r['status']=='complete')item.complete=true;
      _transfers.add(item);
    }
    if(mounted)setState((){});
  }catch(e){debugPrint('Transfer queue restore failed: $e');}
 }
 Future<void> _persistTransfer(_TransferMessage item,{String status='queued',int received=0,int totalChunks=0}) async {
  if(item.id==null)return;
  await LocalStore.saveTransfer({
    'id':item.id,'chatId':widget.chatId,'name':item.name,'size':item.size,
    'mine':item.mine?1:0,'sourcePath':item.sourcePath,'tempPath':item.filePath,
    'receivedBytes':received,'totalChunks':totalChunks,'status':status,
    'updated':DateTime.now().millisecondsSinceEpoch,
  });
 }
 Future<void> _load()async{
  final rows=await LocalStore.messages(widget.chatId); final visible=<Map<String,Object?>>[]; final media=< _TransferMessage>[];
  for(final row in rows){ final body=row['body'] as String;
   if(body.startsWith('NEXUS_FILE_RECORD:')){try{final d=jsonDecode(body.substring(18)) as Map<String,dynamic>;final f=_TransferMessage(d['name'] as String,d['size'] as int,(row['mine'] as int)==1)..complete=true..filePath=d['path'] as String?;final path=f.filePath;if(path!=null&&await File(path).exists()){media.add(f);}else{visible.add({...row,'body':'[File missing locally] ${f.name}'});} }catch(_){visible.add(row);} }
   else {visible.add(row);}
  }
  final queued=< _TransferMessage>[];
  try {
    final transferRows=await LocalStore.transfers(widget.chatId);
    for(final r in transferRows){
      if(r['status']=='complete')continue;
      final item=_TransferMessage(r['name'] as String,r['size'] as int,(r['mine'] as int)==1)
        ..id=r['id'] as String
        ..sourcePath=r['sourcePath'] as String?
        ..filePath=r['tempPath'] as String?
        ..sentBytes=r['receivedBytes'] as int
        ..progress=(r['size'] as int)>0 ? ((r['receivedBytes'] as int)/(r['size'] as int)).clamp(0.0,1.0).toDouble() : 0
        ..queued=true
        ..requested=(r['mine'] as int)==0;
      queued.add(item);
    }
  } catch(e){debugPrint('Could not restore transfer queue: $e');}
  _messages=visible; _transfers
    ..clear()..addAll(media)..addAll(queued);
  if(mounted)setState((){});
 }
 Future<String> _persistMedia(String name, Uint8List bytes) async {final root=await getApplicationDocumentsDirectory();final dir=Directory('${root.path}/nexus_media/${widget.chatId}');await dir.create(recursive:true);final safe=name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'),'_');final path='${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$safe';await File(path).writeAsBytes(bytes,flush:true);return path;}
 Future<void> _saveMediaRecord(_TransferMessage m,String path)async{await LocalStore.addMessage(widget.chatId,'NEXUS_FILE_RECORD:${jsonEncode({'name':m.name,'size':m.size,'path':path})}',m.mine);}

 void _statusSet(String s){if(mounted)setState(()=>_status=s);}
 void _resetIceDiagnostics(){_hostCandidates=0;_srflxCandidates=0;_relayCandidates=0;_otherCandidates=0;_iceState='new';_gatheringState='new';_connectionState='new';}
 void _recordCandidate(RTCIceCandidate candidate){
   final line=(candidate.candidate ?? '').toLowerCase();
   if(line.isEmpty)return;
   if(line.contains(' typ host')){_hostCandidates++;}
   else if(line.contains(' typ srflx')){_srflxCandidates++;}
   else if(line.contains(' typ relay')){_relayCandidates++;}
   else{_otherCandidates++;}
   if(mounted)setState((){});
 }
 Future<void> _peer()async{
   await _close();
   _resetIceDiagnostics();
   _pc=await createPeerConnection(_config);
   _connections[widget.chatId]=_ChatConnection(_pc!,null);
   _pc!.onConnectionState=(s){_connectionState=s.name;_statusSet('Peer connection: ${s.name}');};
   _pc!.onIceConnectionState=(s){_iceState=s.name;_statusSet('ICE: ${s.name}');};
   _pc!.onIceGatheringState=(s){_gatheringState=s.name;if(mounted)setState((){});};
   _pc!.onIceCandidate=(candidate){if(candidate!=null)_recordCandidate(candidate);};
   _pc!.onDataChannel=(d)=>_attach(d);
 }
 void _attach(RTCDataChannel d){
  _dc=d; final pc=_pc;
  if(pc!=null)_connections[widget.chatId]=_ChatConnection(pc,d);
  d.onDataChannelState=(s)=>_statusSet('Data channel: ${s.name}');
  d.onMessage=(m)async{
    if(m.isBinary)return;
    // A hangup is a peer-to-peer control message. End locally without
    // echoing another hangup back to the caller.
    if(m.text.startsWith('NEXUS_CALL_END:')){
      await _endAudioCall(notifyPeer:false);
      _statusSet('The other user ended the audio call');
      return;
    }
    if(m.text.startsWith('NEXUS_CALL_OFFER:')){
      try {
        final packet=jsonDecode(m.text.substring('NEXUS_CALL_OFFER:'.length)) as Map<String,dynamic>;
        if(_callActive || _pendingCallOffer!=null){
          _dc?.send(RTCDataChannelMessage('NEXUS_CALL_REJECT:${jsonEncode({'id':packet['id'],'reason':'busy'})}'));
        } else {
          _pendingCallOffer=packet;
          _showIncomingCallDialog();
        }
      } catch(e){debugPrint('Invalid incoming call offer: $e');}
      return;
    }
    if(m.text.startsWith('NEXUS_CALL_ANSWER:')){
      try {
        final packet=jsonDecode(m.text.substring('NEXUS_CALL_ANSWER:'.length)) as Map<String,dynamic>;
        if(packet['id']==_activeCallId && _pc!=null){
          final answerSdp=packet['sdp'];
          final answerType=packet['type'];
          if(answerSdp is! String || answerSdp.isEmpty || answerType is! String || answerType!='answer'){
            throw Exception('The other device sent an invalid call answer');
          }
          await _pc!.setRemoteDescription(RTCSessionDescription(answerSdp, answerType));
          // The caller's microphone must remain disabled while the call is
          // ringing. Enable it only after the callee has accepted and sent
          // the matching call answer.
          for(final track in _localAudioStream?.getAudioTracks()??<MediaStreamTrack>[]){track.enabled=true;}
          _callMuted=false;
          if(mounted)setState(()=>_callActive=true);
          _statusSet('Audio call connected');
        }
      } catch(e){_snack('Could not accept call: $e');}
      return;
    }
    if(m.text.startsWith('NEXUS_CALL_REJECT:')){
      _activeCallId=null;
      for(final track in _localAudioStream?.getAudioTracks()??<MediaStreamTrack>[]){track.enabled=false;}
      if(mounted)setState(()=>_callActive=false);
      _snack('The other user declined or is busy');
      return;
    }
    if(m.text.startsWith('NEXUS_MEDIA:')){await _receiveChunk(m.text.substring(12));return;}
    if(m.text.startsWith('NEXUS_FILE_OFFER:')){
      try {
        final p=jsonDecode(m.text.substring('NEXUS_FILE_OFFER:'.length)) as Map<String,dynamic>;
        final id=p['id'] as String;
        if(!_transfers.any((x)=>x.id==id)){
          final item=_TransferMessage(p['name'] as String,p['size'] as int,false)..id=id;
          _transfers.add(item);
          if(mounted)setState((){});
        }
      } catch(e){debugPrint('Invalid file offer: $e');}
      return;
    }
    if(m.text.startsWith('NEXUS_TRANSFER_CONTROL:')){
      try {
        final p=jsonDecode(m.text.substring('NEXUS_TRANSFER_CONTROL:'.length)) as Map<String,dynamic>;
        final id=p['id'] as String;
        final matches=_transfers.where((x)=>x.id==id); final item=matches.isEmpty?null:matches.first;
        if(item!=null){
          final action=p['action'];
          if(action=='pause')item.paused=true;
          if(action=='resume')item.paused=false;
          if(action=='cancel')item.cancelled=true;
          if(mounted)setState((){});
        }
      }catch(e){debugPrint('Invalid transfer control: $e');}
      return;
    }
    if(m.text.startsWith('NEXUS_MESSAGE_EDIT:') || m.text.startsWith('NEXUS_MESSAGE_DELETE:') || m.text.startsWith('NEXUS_MESSAGE_REACTION:')){
      try {
        final cut=m.text.indexOf(':');
        final p=jsonDecode(m.text.substring(cut+1)) as Map<String,dynamic>;
        final id=p['id'] as int;
        if(m.text.startsWith('NEXUS_MESSAGE_EDIT:')) await LocalStore.editMessage(id,p['body'] as String);
        else if(m.text.startsWith('NEXUS_MESSAGE_DELETE:')) await LocalStore.deleteMessage(id);
        else await LocalStore.reactMessage(id,p['reaction'] as String?);
        await _load();
      }catch(e){debugPrint('Message sync action failed: $e');}
      return;
    }
    if(m.text.startsWith('NEXUS_FILE_REQUEST:')){
      try {
        final p=jsonDecode(m.text.substring('NEXUS_FILE_REQUEST:'.length)) as Map<String,dynamic>;
        await _sendOfferedFile(p['id'] as String,fromChunk:(p['fromChunk'] as int?)??0);
      } catch(e){_snack('Could not start requested download: $e');}
      return;
    }
    String body=m.text; String? replyBody;
    try{final packet=jsonDecode(m.text);if(packet is Map && packet['type']=='nexus_text_v1'){body=packet['body'] as String? ?? '';replyBody=packet['replyBody'] as String?;}}catch(_){}
    await LocalStore.addMessage(widget.chatId,body,false,replyBody:replyBody);await _load();
  };
}
 Future<void> _waitIce()async{
   // On a reused PeerConnection, ICE may still report Complete from the
   // previous negotiation for a short time after setLocalDescription().
   // Give the native WebRTC stack a moment to publish the new gathering state
   // before treating that old Complete value as the result of this call.
   await Future<void>.delayed(const Duration(milliseconds:350));
   var sawGathering = false;
   for(var i=0;i<120;i++){
     final state = await _pc?.getIceGatheringState();
     if(state==RTCIceGatheringState.RTCIceGatheringStateGathering) sawGathering=true;
     if(state==RTCIceGatheringState.RTCIceGatheringStateComplete){
       // A completed state is usable whether this negotiation reused the
       // existing ICE transport or gathered a fresh candidate set.
       return;
     }
     await Future<void>.delayed(const Duration(milliseconds:250));
   }
   _statusSet(sawGathering ? 'ICE gathering timed out; some candidates may be missing' : 'ICE state did not update; continuing with the available SDP candidates');
 }
 String _networkDiagnostics()=>[
   'Nexus Network diagnostics',
   'Connection: $_connectionState',
   'ICE: $_iceState',
   'Gathering: $_gatheringState',
   'Candidates: host=$_hostCandidates, srflx=$_srflxCandidates, relay=$_relayCandidates, other=$_otherCandidates',
   'Transport: WebRTC ICE with public STUN; TURN is not configured',
 ].join('\n');
 Future<void> _copyDiagnostics()async{await Clipboard.setData(ClipboardData(text:_networkDiagnostics()));_snack('Network diagnostics copied');}
 String _pack(Map<String,dynamic> m)=>'nexus://v2/${base64Url.encode(gzip.encode(utf8.encode(jsonEncode(m)))).replaceAll('=','')}';
 Map<String,dynamic> _unpack(String s){var v=s.trim().replaceAll(RegExp(r'\s+'),'');final z=v.startsWith('nexus://v2/');if(z)v=v.substring(11);else if(v.startsWith('nexus://connect/'))v=v.substring(16);final b=base64Url.decode(base64Url.normalize(v));return jsonDecode(utf8.decode(z?gzip.decode(b):b)) as Map<String,dynamic>;}
 Future<void> _shareConfig() async {
  try {
    if (_link.text.trim().isEmpty) {
      throw Exception('Create or import a configuration first');
    }
    final packet = _unpack(_link.text);
    final bytes = Uint8List.fromList(
      gzip.encode(utf8.encode(jsonEncode(packet))),
    );
    final profileName = await LocalStore.profile();
    final safeName = profileName.trim().replaceAll(
      RegExp(r'[^A-Za-z0-9_-]+'),
      '_',
    );
    final kindName = packet['kind'] == 'offer' ? 'Invite' : 'Answer';
    final fileName =
        'Nexus-$kindName-${safeName.isEmpty ? 'User' : safeName}.nexus';

    // Share bytes directly; no Save dialog or user-visible Downloads file.
    // Android may stage a temporary cache copy to expose a content:// URI.
    await Share.shareXFiles(
      [
        XFile.fromData(
          bytes,
          name: fileName,
          mimeType: 'application/x-nexus',
        ),
      ],
      subject: packet['kind'] == 'offer'
          ? 'Nexus invitation'
          : 'Nexus connection answer',
      text: packet['kind'] == 'offer'
          ? 'Open this Nexus invitation in Nexus Messenger.'
          : 'Open this Nexus answer in Nexus Messenger.',
    );
  } catch (e) {
    _snack('Could not share config: $e');
  }
 }

 Future<void> _importConfig() async {
  try {
    final result = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: ['nexus'], withData: true);
    if (result == null || result.files.isEmpty) return;
    final bytes = result.files.single.bytes;
    if (bytes == null) throw Exception('Could not read configuration file');
    final decoded = utf8.decode(gzip.decode(bytes));
    final packet = jsonDecode(decoded) as Map<String,dynamic>;
    if (packet['kind'] != 'offer' && packet['kind'] != 'answer') throw Exception('Unsupported configuration');
    setState(() => _link.text = _pack(packet));
    _snack(packet['kind'] == 'offer' ? 'Invitation config loaded. Tap Accept invite.' : 'Answer config loaded. Tap Apply answer.');
  } catch (e) { _snack('Could not import config: $e'); }
 }
 Future<void> _createOffer()async{setState(()=>_busy=true);try{await _peer();final d=await _pc!.createDataChannel('nexus-chat',RTCDataChannelInit()..ordered=true);_attach(d);final o=await _pc!.createOffer();await _pc!.setLocalDescription(o);await _waitIce();final l=await _pc!.getLocalDescription();final profile=await LocalStore.profileData();final sessionId = DateTime.now().microsecondsSinceEpoch.toString();
_link.text=_pack({'kind':'offer','sid':sessionId,'sdp':l!.sdp,'type':l.type,'p':{'n':profile['name'],'a':profile['avatar']}});
_sessionChats[sessionId] = widget.chatId;_statusSet('Invite ready. Share the .nexus file; ICE candidates are included.');}catch(e){_snack('Could not create invite: $e');}finally{if(mounted)setState(()=>_busy=false);}}
 Future<void> _accept()async{try{final p=_unpack(_link.text);if(p['kind']!='offer')throw Exception('This is not an invite');
      final inviter=p['p'];
      if (inviter is Map) {
        final inviterName = (inviter['n'] as String?)?.isNotEmpty == true
            ? inviter['n'] as String
            : 'Nexus user';
        final avatarData = inviter['a'];
        final accepted = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Invitation from'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircleAvatar(
                  radius: 38,
                  backgroundImage: avatarData is String ? MemoryImage(base64Decode(avatarData)) : null,
                  child: avatarData is String ? null : const Icon(Icons.person),
                ),
                const SizedBox(height: 10),
                Text(inviterName),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Decline')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Accept')),
            ],
          ),
        );
        if (accepted != true) return;
      }
      setState(()=>_busy=true);await _peer();await _pc!.setRemoteDescription(RTCSessionDescription(p['sdp'],p['type']));if(p['call']=='audio'){if(_localAudioStream==null||_localAudioStream!.getAudioTracks().every((t)=>t.enabled==false)){_localAudioStream=await navigator.mediaDevices.getUserMedia({'audio':true,'video':false});}for(final track in _localAudioStream!.getAudioTracks()){track.enabled=true;await _pc!.addTrack(track,_localAudioStream!);} _callMuted=false;setState(()=>_callActive=true);}final a=await _pc!.createAnswer();await _pc!.setLocalDescription(a);await _waitIce();final l=await _pc!.getLocalDescription();_link.text=_pack({'kind':'answer','sid':p['sid'],'sdp':l!.sdp,'type':l.type});_statusSet('Answer ready. Export the .nexus file and return it to the inviter.');}catch(e){_snack('Could not accept invite: $e');}finally{if(mounted)setState(()=>_busy=false);}}
 Future<void> _apply()async{try{final p=_unpack(_link.text);if(p['kind']!='answer'||_pc==null)throw Exception('Create an invite first');await _pc!.setRemoteDescription(RTCSessionDescription(p['sdp'],p['type']));_statusSet('Answer applied. Waiting for direct ICE connectivity...');}catch(e){_snack('Could not apply answer: $e');}}
 Future<void> _pickFile() async {
  if(_dc?.state!=RTCDataChannelState.RTCDataChannelOpen){_snack('Connect before sending a file');return;}
  try {
    final result=await FilePicker.platform.pickFiles(withData:false);
    if(result==null||result.files.isEmpty)return;
    final f=result.files.single;
    final path=f.path;
    if(path==null)throw Exception('Selected file path is unavailable');
    final file=File(path); final size=await file.length();
    final id=DateTime.now().microsecondsSinceEpoch.toString();
    final item=_TransferMessage(f.name,size,true)..id=id..sourcePath=path..queued=true;
    setState(()=>_transfers.add(item));
    await _persistTransfer(item,status:'offered');
    _dc!.send(RTCDataChannelMessage('NEXUS_FILE_OFFER:${jsonEncode({'id':id,'name':f.name,'size':size})}'));
    _snack('File offer sent. The receiver must tap download.');
  }catch(e){_snack('File send failed: $e');}
 }
 Future<void> _requestFile(_TransferMessage item) async {
  if(_dc?.state!=RTCDataChannelState.RTCDataChannelOpen){_snack('Connect before downloading');return;}
  if(item.id==null)return;
  try {
    item.requested=true;
    _dc!.send(RTCDataChannelMessage('NEXUS_FILE_REQUEST:${jsonEncode({'id':item.id,'fromChunk':item.sentBytes~/9000})}'));
    if(mounted)setState((){});
  } catch(e){item.requested=false;_snack('Download request failed: $e');}
 }
 Future<void> _controlTransfer(_TransferMessage item,String action) async {
  if(item.id==null)return;
  if(action=='pause')item.paused=true;
  if(action=='resume')item.paused=false;
  if(action=='cancel')item.cancelled=true;
  await _persistTransfer(item,status:action);
  try {
    if(_dc?.state==RTCDataChannelState.RTCDataChannelOpen){
      _dc!.send(RTCDataChannelMessage('NEXUS_TRANSFER_CONTROL:${jsonEncode({'id':item.id,'action':action})}'));
    }
  }catch(_){}
  if(mounted)setState((){});
  if(action=='resume' && !item.mine && item.requested) {
    _dc?.send(RTCDataChannelMessage('NEXUS_FILE_REQUEST:${jsonEncode({'id':item.id})}'));
  }
 }
 Future<void> _sendOfferedFile(String id,{int fromChunk=0}) async {
  final item=_transfers.where((x)=>x.id==id).cast<_TransferMessage?>().firstWhere((x)=>x!=null,orElse:()=>null);
  if(item==null||item.sourcePath==null)throw Exception('Source file path is unavailable');
  final file=File(item.sourcePath!);
  if(!await file.exists())throw Exception('Original file is no longer available');
  const chunkBytes=9000;
  final total=(item.size/chunkBytes).ceil();
  item.startedAt??=DateTime.now(); item.cancelled=false; item.paused=false;
  await _persistTransfer(item,status:'sending',totalChunks:total);
  final raf=await file.open();
  try {
    for(var i=fromChunk;i<total;i++){
      while(item.paused&&!item.cancelled){await Future<void>.delayed(const Duration(milliseconds:200));}
      if(item.cancelled){await _persistTransfer(item,status:'cancelled',totalChunks:total);return;}
      if(_dc?.state!=RTCDataChannelState.RTCDataChannelOpen)throw Exception('Connection lost during transfer');
      final offset=i*chunkBytes;
      await raf.setPosition(offset);
      final chunk=await raf.read((item.size-offset)>chunkBytes?chunkBytes:(item.size-offset));
      final packet=jsonEncode({'id':id,'name':item.name,'size':item.size,'index':i,'total':total,'data':base64Encode(chunk)});
      _dc!.send(RTCDataChannelMessage('NEXUS_MEDIA:$packet'));
      item.progress=(i+1)/total;
      item.sentBytes=(offset+chunk.length);
      final elapsed=DateTime.now().difference(item.startedAt!).inMilliseconds/1000;
      if(elapsed>0)item.speedBps=item.sentBytes/elapsed;
      await _persistTransfer(item,status:'sending',received:item.sentBytes,totalChunks:total);
      if(mounted)setState((){});
      await Future<void>.delayed(const Duration(milliseconds:10));
    }
    item.complete=true;item.progress=1;item.filePath=item.sourcePath;
    await _persistTransfer(item,status:'complete',received:item.size,totalChunks:total);
    if(mounted)setState((){});
    await _saveMediaRecord(item,item.filePath!);
  } finally {await raf.close();}
 }
 Future<void> _receiveChunk(String raw) async {
  try{
    final p=jsonDecode(raw) as Map<String,dynamic>;
    final id=p['id'] as String; final total=p['total'] as int; final index=p['index'] as int;
    final name=p['name'] as String; final size=p['size'] as int;
    if(total<1||index<0||index>=total||size<0||size>2*1024*1024*1024)return;
    const chunkBytes=9000;
    late final _IncomingTransfer incoming;
    final existing=_incoming[id];
    if(existing!=null){
      incoming=existing;
    } else {
      final dir=await getApplicationSupportDirectory();
      final transferDir=Directory('${dir.path}/nexus_incomplete/${widget.chatId}');
      await transferDir.create(recursive:true);
      final path='${transferDir.path}/$id.part';
      final file=File(path);
      if(!await file.exists()) await file.create(recursive:true);
      final persisted=await LocalStore.transfers(widget.chatId);
      final old=persisted.where((r)=>r['id']==id).toList();
      final already=old.isEmpty?0:(old.first['receivedBytes'] as int? ?? 0);
      final created=_IncomingTransfer(name,size,total,path)..received=already;
      _incoming[id]=created;
      final matches=_transfers.where((x)=>x.id==id);
      final visible=matches.isEmpty
          ? (_TransferMessage(name,size,false)..id=id..filePath=path..requested=true)
          : matches.first;
      visible.filePath=path;
      visible.requested=true;
      visible.sentBytes=created.received;
      if(!_transfers.contains(visible)) _transfers.add(visible);
      created.visibleItem=visible;
      incoming=created;
      await _persistTransfer(visible,status:'receiving',received:already,totalChunks:total);
    }
    final chunk=base64Decode(p['data'] as String);
    final raf=await File(incoming.path).open(mode:FileMode.append);
    try {await raf.writeFrom(chunk);await raf.flush();} finally {await raf.close();}
    incoming.received+=chunk.length;
    final item=incoming.visibleItem!;
    item.progress=((index+1)/total).clamp(0.0,1.0).toDouble();
    item.sentBytes=(index+1)*chunkBytes>size?size:(index+1)*chunkBytes;
    await _persistTransfer(item,status:'receiving',received:item.sentBytes,totalChunks:total);
    if(index==total-1){
      final completed=File(incoming.path);
      if(await completed.length()>=size){
        final root=await getApplicationDocumentsDirectory();final targetDir=Directory('${root.path}/nexus_media/${widget.chatId}');
        await targetDir.create(recursive:true);
        final safe=name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'),'_');
        final target='${targetDir.path}/${DateTime.now().microsecondsSinceEpoch}_$safe';
        final saved=await completed.rename(target);
        item.filePath=saved.path;item.complete=true;item.progress=1;
        await _persistTransfer(item,status:'complete',received:size,totalChunks:total);
        await _saveMediaRecord(item,saved.path);
        _incoming.remove(id);
      }
    }
    if(mounted)setState((){});
  }catch(e){debugPrint('Bad file chunk: $e');}
 }
 String _mediaReplyLabel(_TransferMessage m) {
  final kind = _mediaKind(m.name);
  final prefix = switch (kind) {
    'image' => 'Photo',
    'audio' => 'Audio',
    'video' => 'Video',
    _ => 'File',
  };
  return '[$prefix] ${m.name} (${(m.size / 1024).toStringAsFixed(1)} KB)';
 }
 String _mediaKind(String name) {
  final ext=name.split('.').last.toLowerCase();
  if(['jpg','jpeg','png','gif','webp','bmp'].contains(ext)) return 'image';
  if(['mp3','m4a','aac','wav','ogg','opus','flac'].contains(ext)) return 'audio';
  if(['mp4','mov','m4v','webm','mkv','avi'].contains(ext)) return 'video';
  return 'file';
 }
 Future<void> _openTransfer(_TransferMessage m) async {
  if(m.bytes==null&&m.filePath!=null&&await File(m.filePath!).exists())m.bytes=await File(m.filePath!).readAsBytes();
  if(m.bytes==null){_snack('Media is not available locally');return;}
  final kind=_mediaKind(m.name);
  if(kind=='file'){await _saveTransfer(m);return;}
  await showDialog<void>(context:context,builder:(_)=>_MediaPreviewDialog(item:m,kind:kind));
 }
 Future<void> _saveTransfer(_TransferMessage m)async{try{if(m.filePath!=null&&await File(m.filePath!).exists()){final bytes=await File(m.filePath!).readAsBytes();final path=await FilePicker.platform.saveFile(fileName:m.name,bytes:bytes);if(path!=null)_snack('File saved');return;}if(m.bytes==null)return;final path=await FilePicker.platform.saveFile(fileName:m.name,bytes:m.bytes);if(path!=null)_snack('File saved');}catch(e){_snack('Save failed: $e');}}
 Future<void> _playTop(_TransferMessage m) async {
  try {
    if (_activeAudio == m && _topPlaying) {
      await _topPlayer.pause();
      if (mounted) setState(() => _topPlaying = false);
      return;
    }
    if (m.filePath == null || !await File(m.filePath!).exists()) {
      throw Exception('Audio file missing');
    }
    await _topPlayer.stop();
    await _topPlayer.setSource(DeviceFileSource(m.filePath!));
    await _topPlayer.resume();
    if (mounted) setState(() { _activeAudio = m; _topPlaying = true; });
  } catch (e) {
    _snack('Audio playback failed: $e');
  }
 }
 Future<void> _forwardInsideNexus(String body) async {
  final chats=await LocalStore.chats();
  if(!mounted||chats.isEmpty){_snack('No destination chats');return;}
  final selected=await showModalBottomSheet<String>(context:context,backgroundColor:const Color(0xff17212b),
    builder:(ctx)=>SafeArea(child:ListView(shrinkWrap:true,children:[
      const ListTile(title:Text('Forward to chat')),
      ...chats.where((c)=>c['id']!=widget.chatId).map((c)=>ListTile(
        leading:const CircleAvatar(child:Icon(Icons.forum_outlined)),
        title:Text(c['name'] as String),
        onTap:()=>Navigator.pop(ctx,c['id'] as String),
      )),
    ])));
  if(selected==null)return;
  final forwarded='Forwarded: $body';
  await LocalStore.addMessage(selected,forwarded,true);
  final conn=_connections[selected];
  if(conn?.dc?.state==RTCDataChannelState.RTCDataChannelOpen){
    conn!.dc!.send(RTCDataChannelMessage(jsonEncode({'type':'nexus_text_v1','body':forwarded,'replyBody':null})));
  }
  _snack('Forwarded to selected chat');
 }
 Future<void> _showMessageActions(Map<String,Object?> message) async {
  final body=message['body'] as String? ?? '';
  final id=message['id'] as int?;
  final mine=(message['mine'] as int? ?? 0)==1;
  final action = await showModalBottomSheet<String>(
    context: context, backgroundColor: const Color(0xff17212b),
    builder: (sheetContext) => SafeArea(child: Wrap(children: [
      ListTile(leading: const Icon(Icons.reply_rounded), title: const Text('Reply'), onTap: () => Navigator.pop(sheetContext, 'reply')),
      ListTile(leading: const Icon(Icons.copy_rounded), title: const Text('Copy'), onTap: () => Navigator.pop(sheetContext, 'copy')),
      ListTile(leading: const Icon(Icons.share_rounded), title: const Text('Forward / share'), onTap: () => Navigator.pop(sheetContext, 'share')),
      if(mine) ListTile(leading: const Icon(Icons.edit_rounded), title: const Text('Edit'), onTap: () => Navigator.pop(sheetContext, 'edit')),
      ListTile(leading: const Icon(Icons.emoji_emotions_outlined), title: const Text('React'), onTap: () => Navigator.pop(sheetContext, 'react')),
      if(mine) ListTile(leading: const Icon(Icons.delete_outline,color: Colors.redAccent), title: const Text('Delete'), onTap: () => Navigator.pop(sheetContext, 'delete')),
    ])),
  );
  if (!mounted || action == null) return;
  if (action == 'reply') setState(() => _replyTo = body);
  if (action == 'copy') { await Clipboard.setData(ClipboardData(text: body)); _snack('Message copied'); }
  if (action == 'share') await _forwardInsideNexus(body);
  if(id==null)return;
  if(action=='edit' && mine){
    final c=TextEditingController(text:body);
    final updated=await showDialog<String>(context:context,builder:(ctx)=>AlertDialog(
      title:const Text('Edit message'),content:TextField(controller:c,maxLines:4,decoration:const InputDecoration(border:OutlineInputBorder())),
      actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('Cancel')),FilledButton(onPressed:()=>Navigator.pop(ctx,c.text.trim()),child:const Text('Save'))]));
    c.dispose();
    if(updated!=null&&updated.isNotEmpty){
      await LocalStore.editMessage(id,updated);
      if(_dc?.state==RTCDataChannelState.RTCDataChannelOpen)_dc!.send(RTCDataChannelMessage('NEXUS_MESSAGE_EDIT:${jsonEncode({'id':id,'body':updated})}'));
      await _load();
    }
  } else if(action=='delete' && mine){
    await LocalStore.deleteMessage(id);
    if(_dc?.state==RTCDataChannelState.RTCDataChannelOpen)_dc!.send(RTCDataChannelMessage('NEXUS_MESSAGE_DELETE:${jsonEncode({'id':id})}'));
    await _load();
  } else if(action=='react'){
    final reaction=await showModalBottomSheet<String>(context:context,builder:(ctx)=>Wrap(
      alignment:WrapAlignment.spaceEvenly,children:['👍','❤️','😂','😮','😢','🔥'].map((e)=>TextButton(onPressed:()=>Navigator.pop(ctx,e),child:Text(e,style:const TextStyle(fontSize:25)))).toList()));
    if(reaction!=null){
      await LocalStore.reactMessage(id,reaction);
      if(_dc?.state==RTCDataChannelState.RTCDataChannelOpen)_dc!.send(RTCDataChannelMessage('NEXUS_MESSAGE_REACTION:${jsonEncode({'id':id,'reaction':reaction})}'));
      await _load();
    }
  }
 }
 Future<void> _toggleVoiceRecording() async {
  try {
    if(!_recordingVoice){
      if(!await _recorder.hasPermission()){_snack('Microphone permission denied');return;}
      final dir=await getTemporaryDirectory();
      final path='${dir.path}/nexus-voice-${DateTime.now().microsecondsSinceEpoch}.m4a';
      await _recorder.start(RecordConfig(encoder:AudioEncoder.aacLc,bitRate:64000,sampleRate:24000),path:path);
      setState((){_recordingVoice=true;_recordingStarted=DateTime.now();});
      return;
    }
    final path=await _recorder.stop();
    setState(()=>_recordingVoice=false);
    if(path==null)return;
    final file=File(path);final size=await file.length();
    if(_dc?.state!=RTCDataChannelState.RTCDataChannelOpen){_snack('Connect before sending voice message');return;}
    final id=DateTime.now().microsecondsSinceEpoch.toString();
    final name='voice_$id.m4a';
    final item=_TransferMessage(name,size,true)..id=id..sourcePath=path..queued=true;
    _transfers.add(item);await _persistTransfer(item,status:'offered');
    _dc!.send(RTCDataChannelMessage('NEXUS_FILE_OFFER:${jsonEncode({'id':id,'name':name,'size':size})}'));
    await LocalStore.addMessage(widget.chatId,'[Voice message offered] $name',true);
    await _load();
  }catch(e){_recordingVoice=false;if(mounted)setState((){});_snack('Voice recording failed: $e');}
 }
 void _showIncomingCallDialog() {
  if(!mounted || _incomingCallDialogOpen || _pendingCallOffer==null)return;
  _incomingCallDialogOpen=true;
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    if(!mounted || _pendingCallOffer==null){_incomingCallDialogOpen=false;return;}
    final packet=_pendingCallOffer!;
    final caller=(packet['name'] as String?)?.trim();
    final accepted=await showDialog<bool>(
      context:context,
      barrierDismissible:false,
      builder:(dialogContext)=>Dialog(
        shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(26)),
        child:Padding(
          padding:const EdgeInsets.fromLTRB(24,28,24,22),
          child:Column(
            mainAxisSize:MainAxisSize.min,
            children:[
              Container(
                width:76,height:76,
                decoration:BoxDecoration(color:Theme.of(dialogContext).colorScheme.primaryContainer,shape:BoxShape.circle),
                child:Icon(Icons.call_rounded,size:36,color:Theme.of(dialogContext).colorScheme.onPrimaryContainer),
              ),
              const SizedBox(height:18),
              Text('Incoming audio call',style:Theme.of(dialogContext).textTheme.titleLarge?.copyWith(fontWeight:FontWeight.w700)),
              const SizedBox(height:8),
              Text(caller?.isNotEmpty==true?caller!:'Nexus user',style:Theme.of(dialogContext).textTheme.titleMedium,textAlign:TextAlign.center),
              const SizedBox(height:6),
              Text('is calling you',style:Theme.of(dialogContext).textTheme.bodyMedium?.copyWith(color:Theme.of(dialogContext).colorScheme.onSurfaceVariant)),
              const SizedBox(height:26),
              Row(children:[
                Expanded(child:OutlinedButton.icon(
                  style:OutlinedButton.styleFrom(minimumSize:const Size.fromHeight(50),foregroundColor:Theme.of(dialogContext).colorScheme.error),
                  onPressed:()=>Navigator.pop(dialogContext,false),
                  icon:const Icon(Icons.call_end_rounded),label:const Text('Decline'),
                )),
                const SizedBox(width:12),
                Expanded(child:FilledButton.icon(
                  style:FilledButton.styleFrom(minimumSize:const Size.fromHeight(50)),
                  onPressed:()=>Navigator.pop(dialogContext,true),
                  icon:const Icon(Icons.call_rounded),label:const Text('Accept'),
                )),
              ]),
            ],
          ),
        ),
      ),
    );
    _incomingCallDialogOpen=false;
    if(!mounted)return;
    if(identical(_pendingCallOffer,packet))_pendingCallOffer=null;
    if(accepted==true){await _acceptIncomingAudioCall(packet);}
    else if(_dc?.state==RTCDataChannelState.RTCDataChannelOpen){
      _dc!.send(RTCDataChannelMessage('NEXUS_CALL_REJECT:${jsonEncode({'id':packet['id'],'reason':'declined'})}'));
    }
  });
 }
 Future<void> _acceptIncomingAudioCall(Map<String,dynamic> packet) async {
  try {
    if(_pc==null || _dc?.state!=RTCDataChannelState.RTCDataChannelOpen)throw Exception('Chat connection is not available');
    await _pc!.setRemoteDescription(RTCSessionDescription(packet['sdp'] as String,packet['type'] as String));
    if(_localAudioStream==null || _localAudioStream!.getAudioTracks().isEmpty){
      _localAudioStream=await navigator.mediaDevices.getUserMedia({'audio':true,'video':false});
    }
    final audioTracks=_localAudioStream!.getAudioTracks();
    for(final track in audioTracks){track.enabled=true;}
    final senders = await _pc!.getSenders();
    final hasAudioSender = senders.any((sender) => sender.track?.kind == 'audio');
    if(!hasAudioSender){for(final track in audioTracks){await _pc!.addTrack(track,_localAudioStream!);}}
    _callMuted=false;
    final answer=await _pc!.createAnswer();
    await _pc!.setLocalDescription(answer);
    await _waitIce();
    final local=await _pc!.getLocalDescription();
    _activeCallId=packet['id'] as String?;
    if(local==null || local.sdp==null || local.sdp!.isEmpty)throw Exception('WebRTC did not produce an audio answer');
    _dc!.send(RTCDataChannelMessage('NEXUS_CALL_ANSWER:${jsonEncode({'id':_activeCallId,'sdp':local.sdp,'type':local.type})}'));
    if(mounted)setState(()=>_callActive=true);
    _statusSet('Audio call accepted; establishing media…');
  } catch(e){
    for(final track in _localAudioStream?.getAudioTracks()??<MediaStreamTrack>[]){track.enabled=false;}
    _activeCallId=null;
    if(mounted)setState(()=>_callActive=false);
    _snack('Could not accept audio call: $e');
    try{_dc?.send(RTCDataChannelMessage('NEXUS_CALL_REJECT:${jsonEncode({'id':packet['id'],'reason':'error'})}'));}catch(_){}
  }
 }
 Future<void> _startAudioCall() async {
  try {
    if(_dc?.state!=RTCDataChannelState.RTCDataChannelOpen || _pc==null){_snack('Connect to the other user before calling');return;}
    if(_callActive || _activeCallId!=null){_snack('A call is already in progress');return;}
    if(_localAudioStream==null || _localAudioStream!.getAudioTracks().isEmpty){
      _localAudioStream=await navigator.mediaDevices.getUserMedia({'audio':true,'video':false});
    }
    final audioTracks=_localAudioStream!.getAudioTracks();
    // Keep the microphone muted throughout the ringing phase. The audio
    // sender can be negotiated in the offer, but no caller audio is emitted
    // until a matching NEXUS_CALL_ANSWER is received.
    for(final track in audioTracks){track.enabled=false;}
    final senders = await _pc!.getSenders();
    final hasAudioSender = senders.any((sender) => sender.track?.kind == 'audio');
    if(!hasAudioSender){for(final track in audioTracks){await _pc!.addTrack(track,_localAudioStream!);}}
    _callMuted=false;
    final offer=await _pc!.createOffer();
    await _pc!.setLocalDescription(offer);
    await _waitIce();
    final local=await _pc!.getLocalDescription();
    final callId=DateTime.now().microsecondsSinceEpoch.toString();
    _activeCallId=callId;
    final profile=await LocalStore.profileData();
    _dc!.send(RTCDataChannelMessage('NEXUS_CALL_OFFER:${jsonEncode({'id':callId,'sdp':local!.sdp,'type':local.type,'name':profile['name']??'Nexus user'})}'));
    _statusSet('Ringing ${widget.chatName}… waiting for acceptance');
    _snack('Call request sent. Waiting for the other user to accept.');
  }catch(e){
    _activeCallId=null;
    for(final track in _localAudioStream?.getAudioTracks()??<MediaStreamTrack>[]){track.enabled=false;}
    _snack('Could not start audio call: $e');
  }
 }
 Future<void> _toggleCallMute() async {
  _callMuted=!_callMuted;
  for(final track in _localAudioStream?.getAudioTracks()??<MediaStreamTrack>[]){track.enabled=!_callMuted;}
  if(mounted)setState((){});
 }
 Future<void> _endAudioCall({bool notifyPeer=true}) async {
  // Notify the remote device before muting locally. Keep the negotiated
  // audio track/transceiver alive so a later call can reuse the connection.
  if(notifyPeer && _dc?.state==RTCDataChannelState.RTCDataChannelOpen){
    try {
      _dc!.send(RTCDataChannelMessage('NEXUS_CALL_END:${DateTime.now().microsecondsSinceEpoch}'));
    } catch(e) { debugPrint('Could not send call-end signal: $e'); }
  }
  for(final track in _localAudioStream?.getAudioTracks()??<MediaStreamTrack>[]){track.enabled=false;}
  _callMuted=false;
  _activeCallId=null;
  _pendingCallOffer=null;
  if(mounted)setState(()=>_callActive=false);
 }
 Future<void> _send()async{final t=_input.text.trim();if(t.isEmpty)return;if(_dc?.state!=RTCDataChannelState.RTCDataChannelOpen){_snack('Connection is not open');return;}try{final quote=_replyTo;final packet=jsonEncode({'type':'nexus_text_v1','body':t,'replyBody':quote});_dc!.send(RTCDataChannelMessage(packet));await LocalStore.addMessage(widget.chatId,t,true,replyBody:quote);_input.clear();setState(()=>_replyTo=null);await _load();}catch(e){_snack('Send failed: $e');}}
 String _deepLinkForCurrentConfig() {
   final packet = _unpack(_link.text);
   final kind = packet['kind'] == 'offer' ? 'invite' : 'answer';
   final encoded = base64Url.encode(gzip.encode(utf8.encode(jsonEncode(packet)))).replaceAll('=', '');
   return 'nexus://$kind/$encoded';
 }
 Future<void> _copyDeepLink() async {
   try {
     if (_link.text.trim().isEmpty) throw Exception('Create or import a configuration first');
     await Clipboard.setData(ClipboardData(text: _deepLinkForCurrentConfig()));
     _snack('Nexus app link copied');
   } catch (e) { _snack('Could not create link: $e'); }
 }
 Future<void> _shareDeepLink() async {
   try {
     if (_link.text.trim().isEmpty) throw Exception('Create or import a configuration first');
     await Share.share(_deepLinkForCurrentConfig(), subject: 'Nexus connection');
   } catch (e) { _snack('Could not share link: $e'); }
 }
 Future<void> _copy()async{await Clipboard.setData(ClipboardData(text:_link.text));_snack('Copied');}
 void _snack(String s){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(s)));}
 Future<void> _close()async{_connections.remove(widget.chatId);try{await _dc?.close();}catch(_){}try{await _pc?.close();}catch(_){} _dc=null;_pc=null;if(mounted)_statusSet('Not connected');}
 @override void dispose(){_input.dispose();_link.dispose();_scroll.dispose();_topPlayer.dispose();unawaited(_recorder.dispose());for(final t in _localAudioStream?.getTracks()??<MediaStreamTrack>[]){t.stop();}_localAudioStream?.dispose();super.dispose();}
 @override
Widget build(BuildContext context) {
  const bg = Color(0xff0e1621);
  const panel = Color(0xff17212b);
  const incoming = Color(0xff182533);
  const outgoing = Color(0xff2b5278);
  const accent = Color(0xff2aabee);

  String clockLabel(Object? value) {
    final millis = value is int ? value : 0;
    if (millis == 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(millis);
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  void showConnectionSettings() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            18, 12, 18, 18 + MediaQuery.of(sheetContext).viewInsets.bottom,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 38, height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                const Text('Connection settings',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                Text(_status, style: const TextStyle(color: Colors.white60, fontSize: 12)),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(12)),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text('Direct connection diagnostics', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                    const SizedBox(height: 6),
                    Text('ICE: $_iceState  ·  Gathering: $_gatheringState', style: const TextStyle(fontSize: 11, color: Colors.white70)),
                    Text('Candidates  host: $_hostCandidates  srflx: $_srflxCandidates  relay: $_relayCandidates', style: const TextStyle(fontSize: 11, color: Colors.white70)),
                    const SizedBox(height: 5),
                    const Text('Direct P2P only. TURN is not configured in v1.', style: TextStyle(fontSize: 10, color: Colors.white54)),
                    Align(alignment: Alignment.centerRight, child: TextButton.icon(onPressed: _copyDiagnostics, icon: const Icon(Icons.copy, size: 15), label: const Text('Copy diagnostics'))),
                  ]),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _link,
                  minLines: 2,
                  maxLines: 5,
                  style: const TextStyle(fontSize: 13),
                  decoration: InputDecoration(
                    hintText: 'Paste invite or answer configuration',
                    filled: true,
                    fillColor: bg,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8, runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _importConfig,
                      icon: const Icon(Icons.file_open, size: 18),
                      label: const Text('Import .nexus'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _copyDeepLink,
                      icon: const Icon(Icons.link, size: 18),
                      label: const Text('Copy app link'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _shareDeepLink,
                      icon: const Icon(Icons.share, size: 18),
                      label: const Text('Share app link'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _shareConfig,
                      icon: const Icon(Icons.share_rounded, size: 18),
                      label: const Text('Share Config'),
                    ),
                    FilledButton.icon(
                      onPressed: _busy ? null : _createOffer,
                      icon: const Icon(Icons.add_link, size: 18),
                      label: const Text('Create invite'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _busy ? null : _accept,
                      icon: const Icon(Icons.login, size: 18),
                      label: const Text('Accept invite'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _apply,
                      icon: const Icon(Icons.check_circle_outline, size: 18),
                      label: const Text('Apply answer'),
                    ),
                    TextButton.icon(
                      onPressed: _close,
                      icon: const Icon(Icons.link_off, size: 18),
                      label: const Text('Disconnect'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  return Scaffold(
    backgroundColor: bg,
    appBar: AppBar(
      backgroundColor: panel,
      elevation: 0,
      titleSpacing: 0,
      title: Row(
        children: [
          CircleAvatar(
            radius: 19,
            backgroundColor: const Color(0xff356b91),
            child: Text(
              widget.chatName.trim().isEmpty
                  ? '?'
                  : widget.chatName.trim().characters.first.toUpperCase(),
              style: const TextStyle(fontWeight: FontWeight.w700, color: Colors.white),
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(widget.chatName,
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                Row(
                  children: [
                    Container(
                      width: 7, height: 7,
                      decoration: BoxDecoration(
                        color: _status.toLowerCase().contains('open') ||
                                _status.toLowerCase().contains('connected') ||
                                _status == 'Answer applied'
                            ? const Color(0xff4dd599) : Colors.white38,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        _status,
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11, color: Colors.white60),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
      actions: [
        IconButton(
          tooltip: 'Search messages',
          onPressed: () => setState(() => _searchingMessages = !_searchingMessages),
          icon: Icon(_searchingMessages ? Icons.close_rounded : Icons.search_rounded),
        ),
        IconButton(
          tooltip: 'Connection settings',
          onPressed: showConnectionSettings,
          icon: const Icon(Icons.tune_rounded),
        ),
        IconButton(
          tooltip: 'Disconnect',
          onPressed: _close,
          icon: const Icon(Icons.link_off_rounded),
        ),
      ],
    ),
    body: Column(
      children: [
        if (_searchingMessages)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: TextField(
              controller: _messageSearch,
              autofocus: true,
              onChanged: (value) => setState(() => _messageQuery = value.trim().toLowerCase()),
              decoration: InputDecoration(
                hintText: 'Search in this conversation',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    _messageSearch.clear();
                    setState(() => _messageQuery = '');
                  },
                ),
                filled: true,
                fillColor: panel,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide.none),
              ),
            ),
          ),
        if (_callActive)
          Material(
            color: const Color(0xff203447),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.call_rounded, color: Color(0xff4dd599)),
              title: const Text('Audio call session'),
              subtitle: const Text('Exchange the Nexus offer/answer to connect audio'),
              trailing: Row(mainAxisSize:MainAxisSize.min,children:[
                IconButton(icon:Icon(_callMuted?Icons.mic_off_rounded:Icons.mic_rounded),onPressed:_toggleCallMute),
                IconButton(icon: const Icon(Icons.call_end_rounded,color: Colors.redAccent),onPressed:_endAudioCall),
              ]),
            ),
          ),
        if (_activeAudio != null)
          Material(
            color: const Color(0xff203447),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.graphic_eq, color: accent),
              title: Text(_activeAudio!.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: const Text('Now playing', style: TextStyle(fontSize: 11)),
              trailing: IconButton(
                icon: Icon(_topPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
                onPressed: () => _playTop(_activeAudio!),
              ),
            ),
          ),
        Expanded(
          child: Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter, end: Alignment.bottomCenter,
                colors: [Color(0xff101c29), bg],
              ),
            ),
            child: ListView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(10, 16, 10, 18),
              children: [
                if (_messages.isEmpty && _transfers.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 90),
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        decoration: BoxDecoration(
                          color: const Color(0x99202f3e),
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: const Column(
                          children: [
                            Icon(Icons.lock_outline, color: Colors.white70, size: 25),
                            SizedBox(height: 7),
                            Text('Your messages stay on this device',
                                style: TextStyle(color: Colors.white70, fontSize: 12)),
                            SizedBox(height: 3),
                            Text('Connect to start chatting',
                                style: TextStyle(color: Colors.white54, fontSize: 11)),
                          ],
                        ),
                      ),
                    ),
                  ),
                ..._messages.where((m) {
                  final body = (m['body'] as String? ?? '').toLowerCase();
                  return _messageQuery.isEmpty || body.contains(_messageQuery);
                }).map((m) {
                  final mine = (m['mine'] as int) == 1;
                  final body = m['body'] as String? ?? '';
                  final reply = m['replyBody'] as String?;
                  return Align(
                    alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                    child: GestureDetector(
                      onLongPress: () => _showMessageActions(m),
                      child: Container(
                        constraints: BoxConstraints(
                          maxWidth: MediaQuery.of(context).size.width * .80,
                          minWidth: 76,
                        ),
                        margin: const EdgeInsets.symmetric(vertical: 3),
                        padding: const EdgeInsets.fromLTRB(11, 8, 9, 6),
                        decoration: BoxDecoration(
                          color: mine ? outgoing : incoming,
                          borderRadius: BorderRadius.only(
                            topLeft: const Radius.circular(15),
                            topRight: const Radius.circular(15),
                            bottomLeft: Radius.circular(mine ? 15 : 4),
                            bottomRight: Radius.circular(mine ? 4 : 15),
                          ),
                          boxShadow: const [
                            BoxShadow(color: Color(0x18000000), blurRadius: 3, offset: Offset(0, 1)),
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if ((m['reaction'] as String?)?.isNotEmpty == true)
                              Align(alignment: Alignment.centerRight, child: Text(m['reaction'] as String, style: const TextStyle(fontSize:18))),
                            if (reply?.isNotEmpty == true)
                              Container(
                                width: double.infinity,
                                margin: const EdgeInsets.only(bottom: 7),
                                padding: const EdgeInsets.fromLTRB(8, 5, 7, 5),
                                decoration: BoxDecoration(
                                  color: const Color(0x252aabee),
                                  border: const Border(left: BorderSide(color: accent, width: 3)),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(reply!,
                                  maxLines: 2, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12, color: Color(0xffc5e8fa))),
                              ),
                            Text('${body}${(m['edited'] as int? ?? 0)==1 ? '  (edited)' : ''}', style: const TextStyle(fontSize: 15, height: 1.32)),
                            const SizedBox(height: 3),
                            Align(
                              alignment: Alignment.bottomRight,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(clockLabel(m['created']),
                                    style: const TextStyle(fontSize: 10, color: Colors.white60)),
                                  if (mine) ...[
                                    const SizedBox(width: 3),
                                    const Icon(Icons.done_all, size: 14, color: Color(0xff8ed6f8)),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
                ..._transfers.map((m) {
                  final kind = _mediaKind(m.name);
                  final mine = m.mine;
                  final icon = kind == 'image' ? Icons.image_rounded
                      : kind == 'audio' ? Icons.audio_file_rounded
                      : kind == 'video' ? Icons.video_file_rounded
                      : Icons.insert_drive_file_rounded;
                  return Align(
                    alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                    child: GestureDetector(
                      onLongPress: () => setState(() => _replyTo = _mediaReplyLabel(m)),
                      child: Container(
                        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * .82),
                        margin: const EdgeInsets.symmetric(vertical: 3),
                        padding: const EdgeInsets.all(9),
                        decoration: BoxDecoration(
                          color: mine ? outgoing : incoming,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 43, height: 43,
                              decoration: BoxDecoration(
                                color: const Color(0x332aabee),
                                borderRadius: BorderRadius.circular(11),
                              ),
                              child: Icon(icon, color: const Color(0xffa9ddf7), size: 24),
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: SizedBox(
                                width: 155,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(m.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                                    const SizedBox(height: 3),
                                    Text(
                                      m.complete ? '${(m.size / 1024).toStringAsFixed(1)} KB'
                                          : (!m.mine && !m.requested ? 'File available · tap download' : '${m.complete ? 'Complete' : m.paused ? 'Paused' : m.queued && !m.requested && !m.mine ? 'Waiting for download' : 'Transferring ${(m.progress * 100).toStringAsFixed(0)}%'}${m.speedBps>0 ? ' · ${(m.speedBps/1024).toStringAsFixed(1)} KB/s · ETA ${((m.size-m.sentBytes)/m.speedBps).ceil()}s' : ''}'),
                                      style: const TextStyle(fontSize: 11, color: Colors.white60),
                                    ),
                                    if (!m.complete && (m.mine || m.requested)) ...[
                                      const SizedBox(height: 5),
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(5),
                                        child: LinearProgressIndicator(value: m.progress, minHeight: 4),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            if (!m.complete && (m.mine || m.requested))
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: m.paused ? 'Resume' : 'Pause',
                                onPressed: () => _controlTransfer(m,m.paused?'resume':'pause'),
                                icon: Icon(m.paused ? Icons.play_arrow_rounded : Icons.pause_rounded,color: Colors.white70),
                              ),
                            if (!m.complete && (m.mine || m.requested))
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: 'Cancel transfer',
                                onPressed: () => _controlTransfer(m,'cancel'),
                                icon: const Icon(Icons.close_rounded,color: Colors.redAccent),
                              ),
                            if (!m.mine && !m.complete && !m.requested)
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: 'Download file',
                                onPressed: () => _requestFile(m),
                                icon: const Icon(Icons.download_rounded, color: Colors.white70),
                              ),
                            if (m.complete)
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: kind == 'file' ? 'Save file' : kind == 'audio' ? 'Play audio' : 'Open media',
                                onPressed: () => kind == 'audio' ? _playTop(m)
                                    : kind == 'file' ? _saveTransfer(m) : _openTransfer(m),
                                icon: Icon(kind == 'file' ? Icons.download_rounded
                                    : kind == 'audio' ? Icons.play_circle_fill_rounded
                                    : Icons.open_in_full_rounded, color: Colors.white70),
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
              ],
            ),
          ),
        ),
        if (_replyTo != null)
          Container(
            color: panel,
            padding: const EdgeInsets.fromLTRB(13, 8, 6, 8),
            child: Row(
              children: [
                const Icon(Icons.reply_rounded, color: accent),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Replying to', style: TextStyle(color: accent, fontSize: 11, fontWeight: FontWeight.w600)),
                      Text(_replyTo!, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, color: Colors.white70)),
                    ],
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() => _replyTo = null),
                  icon: const Icon(Icons.close, color: Colors.white60),
                ),
              ],
            ),
          ),
        Container(
          color: panel,
          padding: const EdgeInsets.fromLTRB(8, 7, 8, 7),
          child: SafeArea(
            top: false,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  tooltip: 'Attach file',
                  onPressed: _pickFile,
                  icon: const Icon(Icons.attach_file_rounded, color: Colors.white70),
                ),
                IconButton(
                  tooltip: _recordingVoice ? 'Stop and send voice message' : 'Record voice message',
                  onPressed: _toggleVoiceRecording,
                  color: _recordingVoice ? Colors.redAccent : Colors.white70,
                  icon: Icon(_recordingVoice ? Icons.stop_circle_rounded : Icons.mic_none_rounded),
                ),
                IconButton(
                  tooltip: (_callActive || _activeCallId!=null) ? 'End audio call' : 'Call user',
                  onPressed: (_callActive || _activeCallId!=null) ? _endAudioCall : _startAudioCall,
                  color: _callActive ? Colors.redAccent : Colors.white70,
                  icon: Icon((_callActive || _activeCallId!=null) ? Icons.call_end_rounded : Icons.call_rounded),
                ),
                Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      color: bg,
                      borderRadius: BorderRadius.circular(23),
                    ),
                    child: TextField(
                      controller: _input,
                      minLines: 1,
                      maxLines: 5,
                      onSubmitted: (_) => _send(),
                      textCapitalization: TextCapitalization.sentences,
                      style: const TextStyle(fontSize: 15),
                      decoration: const InputDecoration(
                        hintText: 'Message',
                        contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                        border: InputBorder.none,
                        isDense: true,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 7),
                SizedBox(
                  width: 45, height: 45,
                  child: FloatingActionButton(
                    heroTag: 'nexus_send_${widget.chatId}',
                    elevation: 0,
                    backgroundColor: accent,
                    onPressed: _send,
                    child: const Icon(Icons.send_rounded, color: Colors.white, size: 21),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}
}

class _IncomingTransfer { final String name; final int size,total; final String path; int received=0; _TransferMessage? visibleItem; _IncomingTransfer(this.name,this.size,this.total,this.path); }
class _TransferMessage { final String name; final int size; final bool mine; String? id; Uint8List? bytes; String? filePath; String? sourcePath; double progress=0; bool complete=false; bool requested=false; bool paused=false; bool cancelled=false; bool queued=false; double speedBps=0; DateTime? startedAt; int sentBytes=0; _TransferMessage(this.name,this.size,this.mine); }

class _ChatConnection { final RTCPeerConnection pc; final RTCDataChannel? dc; const _ChatConnection(this.pc,this.dc); }


class _MediaPreviewDialog extends StatefulWidget {
  final _TransferMessage item;
  final String kind;
  const _MediaPreviewDialog({required this.item,required this.kind});
  @override State<_MediaPreviewDialog> createState()=>_MediaPreviewDialogState();
}

class _MediaPreviewDialogState extends State<_MediaPreviewDialog> {
  final AudioPlayer _audio=AudioPlayer();
  VideoPlayerController? _video;
  bool _audioReady=false;
  bool _playing=false;
  Duration _audioPosition = Duration.zero;
  Duration _audioDuration = Duration.zero;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<Duration>? _durationSubscription;
  StreamSubscription<void>? _completeSubscription;
  String? _error;
  @override void initState(){super.initState();_prepare();}
  Future<void> _prepare() async {
    try {
      final bytes=widget.item.bytes!;
      if(widget.kind=='audio'){
        await _audio.setSourceBytes(bytes);
        if(mounted)setState(()=>_audioReady=true);
      } else if(widget.kind=='video'){
        final dir=await getTemporaryDirectory();
        final file=File('${dir.path}/nexus-preview-${DateTime.now().microsecondsSinceEpoch}-${widget.item.name}');
        await file.writeAsBytes(bytes,flush:true);
        final controller=VideoPlayerController.file(file);
        _video=controller;
        await controller.initialize();
        if(mounted)setState((){});
      }
    } catch(e){if(mounted)setState(()=>_error='Could not open media: $e');}
  }
  @override void dispose(){_audio.dispose();_video?.dispose();super.dispose();}
  String _formatDuration(Duration duration) {
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
  @override Widget build(BuildContext context){
    final item=widget.item;
    return Dialog(child:Padding(padding:const EdgeInsets.all(16),child:Column(mainAxisSize:MainAxisSize.min,children:[
      Row(children:[Expanded(child:Text(item.name,maxLines:1,overflow:TextOverflow.ellipsis,style:Theme.of(context).textTheme.titleMedium)),IconButton(onPressed:()=>Navigator.pop(context),icon:const Icon(Icons.close))]),
      if(_error!=null) Text(_error!),
      if(widget.kind=='image') ConstrainedBox(constraints:const BoxConstraints(maxWidth:700,maxHeight:600),child:InteractiveViewer(child:Image.memory(item.bytes!,fit:BoxFit.contain))),
      if(widget.kind=='audio') Column(children:[
        const Icon(Icons.music_note,size:56),
        Text('${(item.size/1024).toStringAsFixed(1)} KB'),
        const SizedBox(height:12),
        Slider(
          min: 0,
          max: _audioDuration.inMilliseconds > 0 ? _audioDuration.inMilliseconds.toDouble() : 1,
          value: _audioPosition.inMilliseconds.clamp(0, _audioDuration.inMilliseconds > 0 ? _audioDuration.inMilliseconds : 1).toDouble(),
          onChanged: !_audioReady || _audioDuration == Duration.zero ? null : (value) async {
            final position = Duration(milliseconds: value.round());
            await _audio.seek(position);
            if (mounted) setState(() => _audioPosition = position);
          },
        ),
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Text(_formatDuration(_audioPosition), style: const TextStyle(fontSize: 11, color: Colors.white60)),
          Text(_formatDuration(_audioDuration), style: const TextStyle(fontSize: 11, color: Colors.white60)),
        ]),
        Row(mainAxisAlignment:MainAxisAlignment.center,children:[
          IconButton(onPressed:!_audioReady?null:()async{
            final target = _audioPosition - const Duration(seconds: 10);
            await _audio.seek(target < Duration.zero ? Duration.zero : target);
          },icon:const Icon(Icons.replay_10_rounded,size:30)),
          IconButton(onPressed:!_audioReady?null:()async{
            if(_playing){await _audio.pause();}else{await _audio.resume();}
            if(mounted)setState(()=>_playing=!_playing);
          },icon:Icon(_playing?Icons.pause_circle:Icons.play_circle,size:52)),
          IconButton(onPressed:!_audioReady?null:()async{
            final target = _audioPosition + const Duration(seconds: 10);
            await _audio.seek(target > _audioDuration ? _audioDuration : target);
          },icon:const Icon(Icons.forward_10_rounded,size:30)),
          IconButton(onPressed:!_audioReady?null:()async{await _audio.stop();if(mounted)setState(()=>_playing=false);},icon:const Icon(Icons.stop_circle,size:34))
        ])
      ]),
      if(widget.kind=='video') _video==null||!_video!.value.isInitialized?const Padding(padding:EdgeInsets.all(24),child:CircularProgressIndicator()):Column(children:[AspectRatio(aspectRatio:_video!.value.aspectRatio,child:VideoPlayer(_video!)),VideoProgressIndicator(_video!,allowScrubbing:true),IconButton(onPressed:()async{final c=_video!;if(c.value.isPlaying){await c.pause();}else{await c.play();}if(mounted)setState((){});},icon:Icon(_video!.value.isPlaying?Icons.pause:Icons.play_arrow))]),
    ])));
  }
}
