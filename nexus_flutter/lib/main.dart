import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:share_plus/share_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:video_player/video_player.dart';
import 'package:audioplayers/audioplayers.dart';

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
    _db = await openDatabase(path, version: 3, onCreate: (d, v) async {
      await d.execute('CREATE TABLE profile (id INTEGER PRIMARY KEY, name TEXT NOT NULL, avatar TEXT)');
      await d.execute('CREATE TABLE chats (id TEXT PRIMARY KEY, name TEXT NOT NULL, created INTEGER NOT NULL, invite TEXT)');
      await d.execute('CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, chatId TEXT NOT NULL, body TEXT NOT NULL, mine INTEGER NOT NULL, created INTEGER NOT NULL, replyBody TEXT)');
      await d.insert('profile', {'id': 1, 'name': 'Nexus User', 'avatar': null});
    }, onUpgrade: (d, oldVersion, newVersion) async {
      if (oldVersion < 2) await d.execute('ALTER TABLE messages ADD COLUMN replyBody TEXT');
      if (oldVersion < 3) await d.execute('ALTER TABLE profile ADD COLUMN avatar TEXT');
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
  static Future<void> addMessage(String chatId,String body,bool mine,{String? replyBody}) async => (await db).insert('messages', {'chatId':chatId,'body':body,'mine':mine?1:0,'created':DateTime.now().millisecondsSinceEpoch,'replyBody':replyBody});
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
  @override Widget build(BuildContext context)=>FutureBuilder<String>(future:LocalStore.profile(),builder:(c,s){if(!s.hasData)return const Scaffold(body:Center(child:CircularProgressIndicator()));return ChatListPage();});
}

class ChatListPage extends StatefulWidget { const ChatListPage({super.key}); @override State<ChatListPage> createState()=>_ChatListPageState(); }
class _ChatListPageState extends State<ChatListPage> {
  Future<List<Map<String,Object?>>>? _future;
  @override void initState(){super.initState();_reload();}
  void _reload(){_future=LocalStore.chats(); if(mounted)setState((){});}
  Future<void> _profile() async {
    final current = await LocalStore.profileData();
    final ctrl = TextEditingController(text: current['name'] as String? ?? 'Nexus User');
    String? avatar = current['avatar'] as String?;
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Your profile'),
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
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not process profile image')));
                  }
                },
                child: CircleAvatar(
                  radius: 38,
                  backgroundImage: avatar == null ? null : MemoryImage(base64Decode(avatar!)),
                  child: avatar == null ? const Icon(Icons.add_a_photo) : null,
                ),
              ),
              const SizedBox(height: 12),
              TextField(controller: ctrl, decoration: const InputDecoration(labelText: 'Display name')),
              TextButton(onPressed: () => setDialogState(() => avatar = null), child: const Text('Remove photo')),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    if (result == true && ctrl.text.trim().isNotEmpty) {
      await LocalStore.setProfile(ctrl.text.trim(), avatar);
      _reload();
    }
    ctrl.dispose();
  }
  Future<void> _newChat() async {final nameCtrl=TextEditingController(); final name=await showDialog<String>(context:context,builder:(c)=>AlertDialog(title:const Text('New conversation'),content:TextField(controller:nameCtrl,autofocus:true,decoration:const InputDecoration(labelText:'Contact name')),actions:[TextButton(onPressed:()=>Navigator.pop(c),child:const Text('Cancel')),FilledButton(onPressed:()=>Navigator.pop(c,nameCtrl.text.trim()),child:const Text('Create'))])); if(name==null||name.isEmpty)return; final id=DateTime.now().microsecondsSinceEpoch.toString(); await LocalStore.addChat(id,name); _reload(); if(!mounted)return; await Navigator.push(context,MaterialPageRoute(builder:(_)=>ConversationPage(chatId:id,chatName:name))); _reload();}
  Future<void> _backup() async {try{final data=await LocalStore.export();final dir=await getApplicationDocumentsDirectory();final f=File('${dir.path}/nexus-backup-${DateTime.now().millisecondsSinceEpoch}.json');await f.writeAsString(jsonEncode(data));await Share.shareXFiles([XFile(f.path)],text:'Nexus local backup');}catch(e){_snack('Backup failed: $e');}}
  Future<void> _restore() async {try{final r=await FilePicker.platform.pickFiles(type:FileType.custom,allowedExtensions:['json'],withData:true);if(r==null)return;final bytes=r.files.single.bytes;if(bytes==null)throw Exception('Could not read backup');final data=jsonDecode(utf8.decode(bytes)) as Map<String,dynamic>;await LocalStore.restore(data);_reload();_snack('Backup restored');}catch(e){_snack('Restore failed: $e');}}
  void _snack(String s){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(s)));}
  @override Widget build(BuildContext context)=>Scaffold(appBar:AppBar(title:const Text('Nexus'),actions:[IconButton(tooltip:'Profile',onPressed:_profile,icon:const Icon(Icons.person_outline)),PopupMenuButton<String>(onSelected:(v){if(v=='backup')_backup();if(v=='restore')_restore();},itemBuilder:(_)=>const [PopupMenuItem(value:'backup',child:Text('Back up chats')),PopupMenuItem(value:'restore',child:Text('Restore backup'))])]),floatingActionButton:FloatingActionButton(onPressed:_newChat,child:const Icon(Icons.edit)),body:FutureBuilder<List<Map<String,Object?>>>(future:_future,builder:(c,s){if(!s.hasData)return const Center(child:CircularProgressIndicator());final chats=s.data!;if(chats.isEmpty)return const Center(child:Text('No conversations yet\nTap compose to start a chat',textAlign:TextAlign.center));return ListView.separated(itemCount:chats.length,separatorBuilder:(_,__)=>const Divider(height:1,indent:72),itemBuilder:(c,i){final x=chats[i];final name=x['name'] as String;final last=x['lastMessage'] as String? ?? 'Tap to open conversation';return ListTile(leading:CircleAvatar(child:Text(name.isEmpty?'?':name[0].toUpperCase())),title:Text(name),subtitle:Text(last,maxLines:1,overflow:TextOverflow.ellipsis),onTap:()async{await Navigator.push(context,MaterialPageRoute(builder:(_)=>ConversationPage(chatId:x['id'] as String,chatName:name)));_reload();},onLongPress:()async{final ctrl=TextEditingController(text:name);final n=await showDialog<String>(context:context,builder:(c)=>AlertDialog(title:const Text('Rename conversation'),content:TextField(controller:ctrl),actions:[TextButton(onPressed:()=>Navigator.pop(c),child:const Text('Cancel')),FilledButton(onPressed:()=>Navigator.pop(c,ctrl.text.trim()),child:const Text('Save'))]));if(n!=null&&n.isNotEmpty){await LocalStore.renameChat(x['id'] as String,n);_reload();}});});}));
}

class ConversationPage extends StatefulWidget {final String chatId,chatName;const ConversationPage({super.key,required this.chatId,required this.chatName});@override State<ConversationPage> createState()=>_ConversationPageState();}
class _ConversationPageState extends State<ConversationPage>{
  static final Map<String, _ChatConnection> _connections = {};
  RTCPeerConnection? _pc;RTCDataChannel? _dc; final Map<String,_IncomingTransfer> _incoming={}; final List<_TransferMessage> _transfers=[]; static const int _chunkChars=12000;final _input=TextEditingController();final _link=TextEditingController();final _scroll=ScrollController();List<Map<String,Object?>> _messages=[];String _status='Not connected';bool _busy=false; String? _replyTo; _TransferMessage? _activeAudio; final AudioPlayer _topPlayer=AudioPlayer(); bool _topPlaying=false;static const _config={'iceServers':[{'urls':'stun:stun.l.google.com:19302'}]};
 @override void initState(){super.initState(); final saved=_connections[widget.chatId]; if(saved!=null){_pc=saved.pc;_dc=saved.dc;if(_dc!=null)_attach(_dc!);_status='Connection retained';} _load();}
 Future<void> _load()async{
  final rows=await LocalStore.messages(widget.chatId); final visible=<Map<String,Object?>>[]; final media=< _TransferMessage>[];
  for(final row in rows){ final body=row['body'] as String;
   if(body.startsWith('NEXUS_FILE_RECORD:')){try{final d=jsonDecode(body.substring(18)) as Map<String,dynamic>;final f=_TransferMessage(d['name'] as String,d['size'] as int,(row['mine'] as int)==1)..complete=true..filePath=d['path'] as String?;final path=f.filePath;if(path!=null&&await File(path).exists()){f.bytes=await File(path).readAsBytes();media.add(f);}else{visible.add({...row,'body':'[File missing locally] ${f.name}'});} }catch(_){visible.add(row);} }
   else {visible.add(row);}
  }
  _messages=visible; _transfers
    ..clear()..addAll(media);
  if(mounted)setState((){});
 }
 Future<String> _persistMedia(String name, Uint8List bytes) async {final root=await getApplicationDocumentsDirectory();final dir=Directory('${root.path}/nexus_media/${widget.chatId}');await dir.create(recursive:true);final safe=name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'),'_');final path='${dir.path}/${DateTime.now().microsecondsSinceEpoch}_$safe';await File(path).writeAsBytes(bytes,flush:true);return path;}
 Future<void> _saveMediaRecord(_TransferMessage m,String path)async{await LocalStore.addMessage(widget.chatId,'NEXUS_FILE_RECORD:${jsonEncode({'name':m.name,'size':m.size,'path':path})}',m.mine);}

 void _statusSet(String s){if(mounted)setState(()=>_status=s);}
 Future<void> _peer()async{await _close();_pc=await createPeerConnection(_config);_connections[widget.chatId]=_ChatConnection(_pc!,null);_pc!.onConnectionState=(s)=>_statusSet('Connection: ${s.name}');_pc!.onDataChannel=(d)=>_attach(d);}
 void _attach(RTCDataChannel d){_dc=d; final pc=_pc; if(pc!=null)_connections[widget.chatId]=_ChatConnection(pc,d);d.onDataChannelState=(s)=>_statusSet('Channel: ${s.name}');d.onMessage=(m)async{if(m.isBinary)return; if(m.text.startsWith('NEXUS_MEDIA:')){_receiveChunk(m.text.substring(12));return;} String body=m.text; String? replyBody; try{final packet=jsonDecode(m.text);if(packet is Map && packet['type']=='nexus_text_v1'){body=packet['body'] as String? ?? '';replyBody=packet['replyBody'] as String?;}}catch(_){} await LocalStore.addMessage(widget.chatId,body,false,replyBody:replyBody);await _load();};}
 Future<void> _waitIce()async{for(var i=0;i<80;i++){if(await _pc?.getIceGatheringState()==RTCIceGatheringState.RTCIceGatheringStateComplete)return;await Future.delayed(const Duration(milliseconds:250));}}
 String _pack(Map<String,dynamic> m)=>'nexus://v2/${base64Url.encode(gzip.encode(utf8.encode(jsonEncode(m)))).replaceAll('=','')}';
 Map<String,dynamic> _unpack(String s){var v=s.trim().replaceAll(RegExp(r'\s+'),'');final z=v.startsWith('nexus://v2/');if(z)v=v.substring(11);else if(v.startsWith('nexus://connect/'))v=v.substring(16);final b=base64Url.decode(base64Url.normalize(v));return jsonDecode(utf8.decode(z?gzip.decode(b):b)) as Map<String,dynamic>;}
 Future<void> _exportConfig() async {
  try {
    if (_link.text.trim().isEmpty) throw Exception('Create or import a connection configuration first');
    final packet = _unpack(_link.text);
    final bytes = gzip.encode(utf8.encode(jsonEncode(packet)));
    final path = await FilePicker.platform.saveFile(
      fileName: packet['kind'] == 'offer' ? 'Nexus-invite.nexus' : 'Nexus-answer.nexus',
      bytes: Uint8List.fromList(bytes),
    );
    if (path != null) {
      await Share.shareXFiles([XFile(path)], text: packet['kind'] == 'offer' ? 'Nexus invitation' : 'Nexus connection answer');
    }
  } catch (e) { _snack('Could not export config: $e'); }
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
 Future<void> _createOffer()async{setState(()=>_busy=true);try{await _peer();final d=await _pc!.createDataChannel('nexus-chat',RTCDataChannelInit()..ordered=true);_attach(d);final o=await _pc!.createOffer();await _pc!.setLocalDescription(o);await _waitIce();final l=await _pc!.getLocalDescription();final profile=await LocalStore.profileData();_link.text=_pack({'kind':'offer','sdp':l!.sdp,'type':l.type,'p':{'n':profile['name'],'a':profile['avatar']}});_statusSet('Invite ready: share it with contact');}catch(e){_snack('Could not create invite: $e');}finally{if(mounted)setState(()=>_busy=false);}}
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
      setState(()=>_busy=true);await _peer();await _pc!.setRemoteDescription(RTCSessionDescription(p['sdp'],p['type']));final a=await _pc!.createAnswer();await _pc!.setLocalDescription(a);await _waitIce();final l=await _pc!.getLocalDescription();_link.text=_pack({'kind':'answer','sdp':l!.sdp,'type':l.type});_statusSet('Answer ready: export the answer config and send it back');}catch(e){_snack('Could not accept invite: $e');}finally{if(mounted)setState(()=>_busy=false);}}
 Future<void> _apply()async{try{final p=_unpack(_link.text);if(p['kind']!='answer'||_pc==null)throw Exception('Create an invite first');await _pc!.setRemoteDescription(RTCSessionDescription(p['sdp'],p['type']));_statusSet('Answer applied');}catch(e){_snack('Could not apply answer: $e');}}
 Future<void> _pickFile() async {
  if(_dc?.state!=RTCDataChannelState.RTCDataChannelOpen){_snack('Connect before sending a file');return;}
  try {
    final result=await FilePicker.platform.pickFiles(withData:true);
    if(result==null||result.files.isEmpty)return;
    final f=result.files.single; final bytes=f.bytes;
    if(bytes==null)throw Exception('Could not read file bytes');
    final id=DateTime.now().microsecondsSinceEpoch.toString();
    final encoded=base64Encode(bytes); final total=(encoded.length/_chunkChars).ceil();
    final item=_TransferMessage(f.name,bytes.length,true);
    setState(()=>_transfers.add(item));
    for(var i=0;i<total;i++){
      final a=i*_chunkChars; final b=(a+_chunkChars<encoded.length)?a+_chunkChars:encoded.length;
      final packet=jsonEncode({'id':id,'name':f.name,'size':bytes.length,'index':i,'total':total,'data':encoded.substring(a,b)});
      _dc!.send(RTCDataChannelMessage('NEXUS_MEDIA:$packet'));
      item.progress=(i+1)/total; if(mounted)setState((){});
      await Future<void>.delayed(const Duration(milliseconds:8));
    }
    item.bytes=Uint8List.fromList(bytes); item.complete=true; item.filePath=await _persistMedia(f.name,item.bytes!); if(mounted)setState((){});
    await _saveMediaRecord(item,item.filePath!); await _load();
  }catch(e){_snack('File send failed: $e');}
 }
 void _receiveChunk(String raw){
  try{
    final p=jsonDecode(raw) as Map<String,dynamic>; final id=p['id'] as String; final total=p['total'] as int; final index=p['index'] as int;
    if(total<1||index<0||index>=total)return;
    final t=_incoming.putIfAbsent(id,()=>_IncomingTransfer(p['name'] as String,p['size'] as int,total));
    t.parts[index]=p['data'] as String; t.progress=t.parts.length/total;
    if(t.parts.length==total){final bytes=Uint8List.fromList(base64Decode(List.generate(total,(i)=>t.parts[i]??'').join())); final item=_TransferMessage(t.name,t.size,false)..bytes=bytes..complete=true..progress=1; _incoming.remove(id); _persistMedia(t.name,bytes).then((path)async{item.filePath=path;await _saveMediaRecord(item,path);if(mounted){setState(()=>_transfers.add(item));}});}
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
 Future<void> _playTop(_TransferMessage m)async{try{if(_activeAudio==m&&_topPlaying){await _topPlayer.pause();setState(()=>_topPlaying=false);return;}if(m.filePath==null||!await File(m.filePath!).exists())throw Exception('Audio file missing');await _topPlayer.stop();await _topPlayer.setSource(DeviceFileSource(m.filePath!));await _topPlayer.resume();setState(()=>_activeAudio=m);setState(()=>_topPlaying=true);_topPlayer.onPlayerComplete.listen((_){if(mounted)setState(()=>_topPlaying=false);});}catch(e){_snack('Audio playback failed: $e');}}
 Future<void> _send()async{final t=_input.text.trim();if(t.isEmpty)return;if(_dc?.state!=RTCDataChannelState.RTCDataChannelOpen){_snack('Connection is not open');return;}try{final quote=_replyTo;final packet=jsonEncode({'type':'nexus_text_v1','body':t,'replyBody':quote});_dc!.send(RTCDataChannelMessage(packet));await LocalStore.addMessage(widget.chatId,t,true,replyBody:quote);_input.clear();setState(()=>_replyTo=null);await _load();}catch(e){_snack('Send failed: $e');}}
 Future<void> _copy()async{await Clipboard.setData(ClipboardData(text:_link.text));_snack('Copied');}
 void _snack(String s){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(s)));}
 Future<void> _close()async{_connections.remove(widget.chatId);try{await _dc?.close();}catch(_){}try{await _pc?.close();}catch(_){} _dc=null;_pc=null;if(mounted)_statusSet('Not connected');}
 @override void dispose(){_input.dispose();_link.dispose();_scroll.dispose();_topPlayer.dispose();super.dispose();}
 @override
Widget build(BuildContext context) {
  return Scaffold(
    appBar: AppBar(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(widget.chatName),
          Text(_status, style: const TextStyle(fontSize: 11, color: Colors.white60)),
        ],
      ),
      actions: [
        IconButton(tooltip: 'Create invite', onPressed: _busy ? null : _createOffer, icon: const Icon(Icons.link)),
        IconButton(tooltip: 'Close connection', onPressed: _close, icon: const Icon(Icons.call_end)),
      ],
    ),
    body: Column(
      children: [
        Material(
          color: const Color(0xff17212b),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              children: [
                TextField(controller: _link, minLines: 1, maxLines: 3, decoration: const InputDecoration(hintText: 'Paste invite or answer link (optional)')),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton.icon(onPressed: _importConfig, icon: const Icon(Icons.upload_file), label: const Text('Import config')),
                    TextButton.icon(onPressed: _exportConfig, icon: const Icon(Icons.save_alt), label: const Text('Export config')),
                    TextButton.icon(onPressed: _accept, icon: const Icon(Icons.login), label: const Text('Accept invite')),
                    TextButton.icon(onPressed: _apply, icon: const Icon(Icons.check), label: const Text('Apply answer')),
                  ],
                ),
              ],
            ),
          ),
        ),
        if(_activeAudio!=null) Material(color:const Color(0xff203447),child:ListTile(leading:const Icon(Icons.music_note),title:Text(_activeAudio!.name,maxLines:1,overflow:TextOverflow.ellipsis),subtitle:const Text('Now playing'),trailing:IconButton(icon:Icon(_topPlaying?Icons.pause:Icons.play_arrow),onPressed:()=>_playTop(_activeAudio!)))),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              ..._messages.map((m) {
                final mine = (m['mine'] as int) == 1;
                return Align(
                  alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 4),
                    padding: const EdgeInsets.all(12),
                    constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * .78),
                    decoration: BoxDecoration(
                      color: mine ? const Color(0xff2b5278) : const Color(0xff182533),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: GestureDetector(
                      onLongPress: () => setState(() => _replyTo = m['body'] as String),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        if ((m['replyBody'] as String?)?.isNotEmpty == true) Container(margin: const EdgeInsets.only(bottom: 6), padding: const EdgeInsets.only(left: 8), decoration: const BoxDecoration(border: Border(left: BorderSide(color: Color(0xff2aabee), width: 3))), child: Text(m['replyBody'] as String, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: Colors.white70))),
                        Text(m['body'] as String),
                      ]),
                    ),
                  ),
                );
              }),
              ..._transfers.map((m) => Align(
                alignment: m.mine ? Alignment.centerRight : Alignment.centerLeft,
                child: GestureDetector(
                  onLongPress: () => setState(() => _replyTo = _mediaReplyLabel(m)),
                  child: Container(
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: const Color(0xff182533), borderRadius: BorderRadius.circular(14)),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(_mediaKind(m.name)=='image'?Icons.image:(_mediaKind(m.name)=='audio'?Icons.audio_file:(_mediaKind(m.name)=='video'?Icons.video_file:Icons.insert_drive_file))),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 150,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(m.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                            Text(
                              m.complete ? '${(m.size / 1024).toStringAsFixed(1)} KB' : '${(m.progress * 100).toStringAsFixed(0)}%',
                              style: const TextStyle(fontSize: 11),
                            ),
                            if (!m.complete) LinearProgressIndicator(value: m.progress),
                          ],
                        ),
                      ),
                      if (m.complete) IconButton(tooltip: _mediaKind(m.name)=='file'?'Save file':'Open media',onPressed:()=>_mediaKind(m.name)=='audio'?_playTop(m):_openTransfer(m),icon:Icon(_mediaKind(m.name)=='file'?Icons.download:(_mediaKind(m.name)=='audio'?Icons.play_circle_outline:Icons.open_in_full))),
                    ],
                  ),
                  ),
                ),
              )),
            ],
          ),
        ),
        if (_replyTo != null) Container(color: const Color(0xff203447), padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6), child: Row(children: [const Icon(Icons.reply, color: Color(0xff2aabee)), const SizedBox(width: 8), Expanded(child: Text(_replyTo!, maxLines: 1, overflow: TextOverflow.ellipsis)), IconButton(onPressed: () => setState(() => _replyTo = null), icon: const Icon(Icons.close))])),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(controller: _input, minLines: 1, maxLines: 4, onSubmitted: (_) => _send(), decoration: const InputDecoration(hintText: 'Message')),
                ),
                IconButton(onPressed: _pickFile, icon: const Icon(Icons.attach_file)),
                IconButton.filled(onPressed: _send, icon: const Icon(Icons.send)),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}
}

class _IncomingTransfer { final String name; final int size,total; final Map<int,String> parts={}; double progress=0; _IncomingTransfer(this.name,this.size,this.total); }
class _TransferMessage { final String name; final int size; final bool mine; Uint8List? bytes; String? filePath; double progress=0; bool complete=false; _TransferMessage(this.name,this.size,this.mine); }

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
  @override Widget build(BuildContext context){
    final item=widget.item;
    return Dialog(child:Padding(padding:const EdgeInsets.all(16),child:Column(mainAxisSize:MainAxisSize.min,children:[
      Row(children:[Expanded(child:Text(item.name,maxLines:1,overflow:TextOverflow.ellipsis,style:Theme.of(context).textTheme.titleMedium)),IconButton(onPressed:()=>Navigator.pop(context),icon:const Icon(Icons.close))]),
      if(_error!=null) Text(_error!),
      if(widget.kind=='image') ConstrainedBox(constraints:const BoxConstraints(maxWidth:700,maxHeight:600),child:InteractiveViewer(child:Image.memory(item.bytes!,fit:BoxFit.contain))),
      if(widget.kind=='audio') Column(children:[const Icon(Icons.music_note,size:56),Text('${(item.size/1024).toStringAsFixed(1)} KB'),const SizedBox(height:12),Row(mainAxisAlignment:MainAxisAlignment.center,children:[IconButton(onPressed:!_audioReady?null:()async{if(_playing){await _audio.pause();}else{await _audio.resume();}if(mounted)setState(()=>_playing=!_playing);},icon:Icon(_playing?Icons.pause_circle:Icons.play_circle,size:48)),IconButton(onPressed:!_audioReady?null:()async{await _audio.stop();if(mounted)setState(()=>_playing=false);},icon:const Icon(Icons.stop_circle,size:40))])]),
      if(widget.kind=='video') _video==null||!_video!.value.isInitialized?const Padding(padding:EdgeInsets.all(24),child:CircularProgressIndicator()):Column(children:[AspectRatio(aspectRatio:_video!.value.aspectRatio,child:VideoPlayer(_video!)),VideoProgressIndicator(_video!,allowScrubbing:true),IconButton(onPressed:()async{final c=_video!;if(c.value.isPlaying){await c.pause();}else{await c.play();}if(mounted)setState((){});},icon:Icon(_video!.value.isPlaying?Icons.pause:Icons.play_arrow))]),
    ])));
  }
}
